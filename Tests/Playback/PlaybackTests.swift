import AVFAudio
import Foundation
import os
import Synchronization
import Testing
@testable import App

/// Playing recorded sound back: the change of speed without a change of pitch, the sound
/// following the playhead, the player with its source and output, what the library gives
/// it, and that what is played is not recorded again. Nothing here makes a sound.
@Suite(.temporaryFolder) struct PlaybackTests {
    private static let rate = SoundTrack.sampleRate

    /// A tone of 220 Hz at half of full scale.
    private static func tone(sampleCount: Int) -> [Float] {
        (0..<sampleCount).map { Float(sin(Double($0) * 2 * .pi * 220 / Double(rate)) * 0.5) }
    }

    /// Reads `samples` as a source that holds nothing beyond its ends.
    private static func source(_ samples: [Float]) -> TimeStretcher.Source {
        { start, count in (start..<(start + count)).map { $0 >= 0 && $0 < samples.count ? samples[$0] : 0 } }
    }

    /// Plays `samples` through at a speed, as the player does: a frame each hop, from where
    /// the speed has taken the place in the sound.
    private static func stretched(_ samples: [Float], rate speed: Double) -> [Float] {
        var stretcher = TimeStretcher(sampleRate: rate)
        var output: [Float] = []
        var position = speed < 0 ? Double(samples.count - 1) : 0
        while position >= 0, position < Double(samples.count) {
            output += stretcher.next(at: Int(position.rounded()), direction: speed < 0 ? -1 : 1, from: source(samples))
            position += speed * Double(stretcher.hop)
        }
        return output + stretcher.next(at: nil, from: source(samples))
    }

    /// The tone's frequency from its zero crossings, and its level, away from the ends.
    private static func measure(_ samples: [Float]) -> (frequency: Double, rootMeanSquare: Double) {
        let body = Array(samples[(rate / 10)..<(samples.count - rate / 10)])
        let crossings = zip(body, body.dropFirst()).count { $0 < 0 && $1 >= 0 }
        let energy = body.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (Double(crossings) * Double(rate) / Double(body.count), (energy / Double(body.count)).squareRoot())
    }

    // MARK: Speed without a change of pitch

    @Test func soundAtItsOwnSpeedComesOutAsItWentIn() {
        // Noise has no period to line up on: only the place that follows is like it.
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<(Self.rate * 2)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
        let output = Self.stretched(noise, rate: 1)
        let hop = TimeStretcher(sampleRate: Self.rate).hop
        // The first half frame fades in; from there on every sample is the source's.
        let difference = zip(output[hop..<noise.count], noise[hop...]).map { abs($0 - $1) }.max() ?? 1
        #expect(difference < 1e-5)
    }

    @Test(arguments: [0.5, 0.75, 1.5, 2, 3, 8])
    func anotherSpeedChangesTheLengthAndNotThePitch(speed: Double) {
        let output = Self.stretched(Self.tone(sampleCount: Self.rate * 4), rate: speed)
        #expect(abs(Double(output.count) / Double(Self.rate) - 4 / speed) < 0.1)
        let measured = Self.measure(output)
        #expect(abs(measured.frequency - 220) < 3)
        // Frames joined out of step would cancel; joined in step the tone keeps its level.
        #expect(abs(measured.rootMeanSquare - 0.5 / 2.0.squareRoot()) < 0.02)
    }

    @Test func backwardIsTheSoundFromItsEndToItsStart() {
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<(Self.rate * 2)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
        let output = Self.stretched(noise, rate: -1)
        let hop = TimeStretcher(sampleRate: Self.rate).hop
        let reversed = Array(noise.reversed())
        let difference = zip(output[hop..<noise.count], reversed[hop...]).map { abs($0 - $1) }.max() ?? 1
        #expect(difference < 1e-5)
    }

    @Test func aChangeOfSpeedOrOfPlaceLeavesNoClick() {
        let tone = Self.tone(sampleCount: Self.rate * 10)
        var stretcher = TimeStretcher(sampleRate: Self.rate)
        var output: [Float] = []
        var position = 0.0
        // Faster, slower, a jump ahead, backward, a stop and a start.
        let course: [(speed: Double?, hops: Int)] = [(1, 20), (2.5, 20), (0.5, 20), (1, 5), (-1, 20), (nil, 3), (1, 20)]
        for (index, part) in course.enumerated() {
            if index == 3 { position += Double(Self.rate) * 3 }
            for _ in 0..<part.hops {
                output += stretcher.next(at: part.speed.map { _ in Int(position.rounded()) }, direction: (part.speed ?? 1) < 0 ? -1 : 1, from: Self.source(tone))
                position += (part.speed ?? 0) * Double(stretcher.hop)
            }
        }
        // No step between two samples is larger than the tone's own steepest, with room
        // for two frames that cross-fade.
        let steepest = 0.5 * 2 * Double.pi * 220 / Double(Self.rate)
        let largest = zip(output, output.dropFirst()).map { abs(Double($1) - Double($0)) }.max() ?? 1
        #expect(largest < steepest * 2)
    }

    @Test func whereNothingWasRecordedNothingIsHeard() {
        var samples = Self.tone(sampleCount: Self.rate * 3)
        for index in Self.rate..<(2 * Self.rate) { samples[index] = 0 }
        let output = Self.stretched(samples, rate: 1)
        let frame = TimeStretcher(sampleRate: Self.rate).frameLength
        #expect(output[(Self.rate + frame)..<(2 * Self.rate - frame)].allSatisfy { $0 == 0 })
        #expect((output[(2 * Self.rate + frame)...].map(abs).max() ?? 0) > 0.4)
        // With no frame asked for, the last one fades out and silence follows.
        var stretcher = TimeStretcher(sampleRate: Self.rate)
        _ = stretcher.next(at: 0, from: Self.source(samples))
        _ = stretcher.next(at: nil, from: Self.source(samples))
        #expect(stretcher.next(at: nil, from: Self.source(samples)).allSatisfy { $0 == 0 })
        #expect(stretcher.continuation == nil)
    }

    // MARK: Following the playhead

    @Test func atRestTheSoundGoesOnAtItsOwnSpeedUpToItsLimit() {
        var follower = PlayheadFollower(sampleRate: Self.rate, position: 1000, limit: 1000 + 3 * 372)
        #expect(follower.step(count: 372, continuation: nil) == .frame(position: 1000, direction: 1))
        // The frame was taken a little off the place asked for: the sound goes on from where it was taken.
        #expect(follower.step(count: 372, continuation: 1380) == .frame(position: 1380, direction: 1))
        #expect(follower.rate == 1)
        #expect(follower.step(count: 372, continuation: 1752) == .frame(position: 1752, direction: 1))
        #expect(follower.step(count: 372, continuation: 2124) == .silence)
        #expect(follower.rate == 0)
    }

    @Test func theSoundComesToWhereThePlayheadWasMovedWithoutPassingIt() {
        var follower = PlayheadFollower(sampleRate: Self.rate, position: 0, limit: 1e9)
        let target = Double(Self.rate) * 2
        follower.scrub(to: target)
        var positions: [Double] = []
        for _ in 0..<60 {
            _ = follower.step(count: 372, continuation: nil)
            positions.append(follower.position)
        }
        #expect(positions.allSatisfy { $0 <= target + 1 })
        #expect(zip(positions, positions.dropFirst()).allSatisfy { $1 >= $0 })
        #expect(abs((positions.last ?? 0) - target) < 16)
        // The playhead moved back: the sound is read backward.
        follower.scrub(to: 0)
        var heading = 0
        for _ in 0..<5 {
            if case .frame(_, let direction) = follower.step(count: 372, continuation: nil) { heading = direction }
        }
        #expect(heading == -1)
        #expect(follower.rate < 0)
        // Left alone, it goes on forward from where it is.
        follower.rest()
        let place = follower.position
        #expect(follower.step(count: 372, continuation: nil) == .frame(position: Int(place.rounded()), direction: 1))
    }

    @Test func soundThatPassesFasterThanItCanBeHeardIsSilence() {
        var follower = PlayheadFollower(sampleRate: Self.rate, position: 0, limit: 1e12)
        // An hour away: on the way there the sound passes hundreds of times too fast.
        follower.scrub(to: Double(Self.rate) * 3600)
        var steps: [PlayheadFollower.Step] = []
        for _ in 0..<10 { steps.append(follower.step(count: 372, continuation: nil)) }
        #expect(steps.dropFirst().allSatisfy { $0 == .silence })
        #expect(abs(follower.rate) > PlayheadFollower.rates.upperBound)
    }

    // MARK: The player

    /// A source held in memory: sample `n` of the line is `samples[n - first]`.
    private struct MemorySource: PlaybackSource {
        let first: Int
        let samples: [Float]

        func block(_ index: Int) async -> [Float]? {
            let start = index * PlaybackTime.blockLength
            let block = (start..<(start + PlaybackTime.blockLength)).map { sample -> Float in
                sample >= first && sample < first + samples.count ? samples[sample - first] : 0
            }
            return block.contains { $0 != 0 } ? block : nil
        }
    }

    /// A source that takes a while to read each block, as a file does.
    private struct SlowSource: PlaybackSource {
        let source: MemorySource
        let delay: Duration

        func block(_ index: Int) async -> [Float]? {
            try? await Task.sleep(for: delay)
            return await source.block(index)
        }
    }

    /// An output that keeps what it is given and hears it when the test says so.
    private final class HeldOutput: SoundOutput {
        private struct State {
            var samples: [Float] = []
            var heardCount = 0
            var isStarted = false
        }

        private let state = Mutex(State())

        func start() throws { state.withLock { $0.isStarted = true } }
        func stop() { state.withLock { $0.isStarted = false } }
        func enqueue(_ samples: [Float]) { state.withLock { $0.samples += samples } }
        var waitingSampleCount: Int { state.withLock { $0.samples.count - $0.heardCount } }
        var samples: [Float] { state.withLock { $0.samples } }
        var isStarted: Bool { state.withLock { $0.isStarted } }
        /// Everything given so far has been heard.
        func hearAll() { state.withLock { $0.heardCount = $0.samples.count } }
        /// `count` more samples have been heard.
        func hear(_ count: Int) { state.withLock { $0.heardCount = min($0.heardCount + count, $0.samples.count) } }
    }

    /// Has the player make `seconds` more of sound, as its loop does while the output hears it.
    private static func play(_ player: SoundPlayer, into output: HeldOutput, seconds: Double) async {
        let wanted = Double(output.samples.count) + seconds * Double(rate)
        while Double(output.samples.count) < wanted {
            output.hearAll()
            // The player's own loop may be the one that makes the sound.
            await player.fill()
            await Task.yield()
        }
    }

    private static let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test(.timeLimit(.minutes(1))) func thePlayerPlaysTheSoundOfAMomentAndGoesOnThroughSilence() async {
        // One second of sound, one of nothing, one of sound.
        var generator = SystemRandomNumberGenerator()
        var samples = (0..<(3 * Self.rate)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
        for index in Self.rate..<(2 * Self.rate) { samples[index] = 0 }
        let first = Int(PlaybackTime.sample(at: Self.start))
        let output = HeldOutput()
        let player = SoundPlayer(source: MemorySource(first: first, samples: samples), output: output)
        await player.perform(.start(at: Self.start, limit: Self.start.addingTimeInterval(2.5)))
        #expect(output.isStarted)
        await Self.play(player, into: output, seconds: 3)

        let heard = output.samples
        let hop = TimeStretcher(sampleRate: Self.rate).hop
        // After the fade-in, the sound as recorded, the silence at its length, and the sound again.
        #expect(zip(heard[hop..<(Self.rate * 5 / 2 - hop)], samples[hop...]).allSatisfy { abs($0 - $1) < 1e-5 })
        // At the limit the player stops making sound and says that nothing plays.
        #expect(heard[(Self.rate * 5 / 2 + 2 * hop)...].allSatisfy { $0 == 0 })
        #expect(await player.playingDate == nil)

        await player.perform(.stop)
        #expect(!output.isStarted)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [0, 3, 30])
    func soundAcrossBlocksThatTakeTimeToReadIsPlayedAsRecorded(milliseconds: Int) async {
        // Forty seconds of noise from a block's edge on: three blocks, each read while the
        // sound before it plays, and the first two read before any sound is made, while
        // the player's own loop asks for sound as well.
        var generator = SystemRandomNumberGenerator()
        let samples = (0..<(40 * Self.rate)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
        let first = Int(PlaybackTime.sample(at: Self.start))
        let output = HeldOutput()
        let source = SlowSource(source: MemorySource(first: first, samples: samples), delay: .milliseconds(milliseconds))
        let player = SoundPlayer(source: source, output: output)
        await player.perform(.start(at: Self.start, limit: Self.start.addingTimeInterval(40)))
        await Self.play(player, into: output, seconds: 39)
        let heard = output.samples
        let hop = TimeStretcher(sampleRate: Self.rate).hop
        let wrong = zip(heard[hop..<(39 * Self.rate)], samples[hop...]).enumerated().first { abs($1.0 - $1.1) > 1e-5 }?.offset
        #expect(wrong == nil)
        await player.perform(.stop)
    }

    @Test(.timeLimit(.minutes(1))) func thePlayerFollowsTheUsersMovementThenGoesOnFromThere() async throws {
        let tone = Self.tone(sampleCount: 20 * Self.rate)
        let first = Int(PlaybackTime.sample(at: Self.start))
        let output = HeldOutput()
        let player = SoundPlayer(source: MemorySource(first: first, samples: tone), output: output)
        let limit = Self.start.addingTimeInterval(20)
        await player.perform(.start(at: Self.start, limit: limit))
        await Self.play(player, into: output, seconds: 0.5)
        let before = try #require(await player.playingDate)
        // The moment heard: what was made less what still waits, which is at most the lead.
        #expect(abs(before.timeIntervalSince(Self.start) - 0.5) <= SoundPlayer.lead + 0.05)

        // The user scrolls four seconds ahead in two seconds: twice the sound's speed.
        let scrubStart = output.samples.count
        for step in 1...40 {
            await player.perform(.scrub(to: before.addingTimeInterval(Double(step) / 10), limit: limit))
            // While the user moves the timeline, the timeline is not moved by the sound.
            #expect(await player.playingDate == nil)
            await Self.play(player, into: output, seconds: 0.05)
        }
        // What was heard on the way is the tone at its pitch.
        let passed = Array(output.samples[(scrubStart + Self.rate / 2)..<(scrubStart + Self.rate * 2)])
        let crossings = zip(passed, passed.dropFirst()).count { $0 < 0 && $1 >= 0 }
        #expect(abs(Double(crossings) / 1.5 - 220) < 4)

        // The user lets go: after a moment the sound goes on by itself from where it was left.
        try await Task.sleep(for: SoundPlayer.restDelay + .milliseconds(50))
        await Self.play(player, into: output, seconds: 1)
        let after = try #require(await player.playingDate)
        #expect(after.timeIntervalSince(before) > 4.5 && after.timeIntervalSince(before) < 5.5)

        // A jump: the sound goes on from the new place at once.
        await player.perform(.seek(to: Self.start.addingTimeInterval(15), limit: limit))
        await Self.play(player, into: output, seconds: 0.5)
        let jumped = try #require(await player.playingDate)
        #expect(abs(jumped.timeIntervalSince(Self.start) - 15.5) < 0.2)
    }

    @Test(.timeLimit(.minutes(1))) func theEnginePlaysWhatItIsGivenAndCountsWhatWasHeard() throws {
        // The engine as the app uses it, except that it renders at 48 kHz into memory
        // where the app's plays on a device.
        let output = EngineSoundOutput(destination: .rendering(sampleRate: 48_000))
        #expect(output.waitingSampleCount == .max)
        try output.start()
        #expect(output.waitingSampleCount == 0)
        let tone = Self.tone(sampleCount: Self.rate)
        for start in stride(from: 0, to: tone.count, by: 400) { output.enqueue(Array(tone[start..<(start + 400)])) }
        #expect(output.waitingSampleCount == Self.rate)

        // Half of it is heard: half of it still waits.
        var rendered = try output.render(frameCount: 24_000)
        #expect(abs(output.waitingSampleCount - Self.rate / 2) <= 800)
        rendered += try output.render(frameCount: 30_000)
        #expect(output.waitingSampleCount == 0)
        // The second of the tone, at the device's rate, at its pitch and level, then silence.
        let body = Array(rendered[4_800..<43_200])
        let crossings = zip(body, body.dropFirst()).count { $0 < 0 && $1 >= 0 }
        #expect(abs(Double(crossings) / 0.8 - 220) < 3)
        let level = (body.reduce(0) { $0 + $1 * $1 } / Float(body.count)).squareRoot()
        #expect(abs(level - 0.354) < 0.02)
        #expect(rendered[50_000...].allSatisfy { abs($0) < 1e-4 })
        output.stop()
        #expect(output.waitingSampleCount == .max)
    }

    /// The engine on the Mac's own output device, given half a second of silence: it
    /// starts, takes the silence at the speed of the clock, and stops. Nothing is heard.
    @Test(.timeLimit(.minutes(1)), .liveSystem) func theEngineStartsOnTheMacsOutputAndKeepsTime() async throws {
        let output = EngineSoundOutput(destination: .device)
        try output.start()
        output.enqueue([Float](repeating: 0, count: Self.rate / 2))
        #expect(output.waitingSampleCount > Self.rate / 4)
        let started = ContinuousClock.now
        while output.waitingSampleCount > 0, ContinuousClock.now - started < .seconds(5) { try await Task.sleep(for: .milliseconds(10)) }
        let taken = (ContinuousClock.now - started) / .seconds(1)
        #expect(output.waitingSampleCount == 0)
        #expect(taken > 0.3 && taken < 1.5)
        output.stop()
        #expect(output.waitingSampleCount == .max)
    }

    // MARK: What the library gives

    @Test(.timeLimit(.minutes(1))) func theLibrarysSoundIsBothTracksAtTheirMomentsWithoutExcludedApps() async throws {
        let directory = TemporaryFolder.current.appending(path: "PlaybackTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        // A recording that starts two seconds into a block: the Mac's sound for four
        // seconds, with the microphone's from its third second on.
        let block = Int(PlaybackTime.sample(at: Self.start)) / PlaybackTime.blockLength + 1
        let blockStart = PlaybackTime.date(ofSample: Double(block * PlaybackTime.blockLength))
        let soundStart = blockStart.addingTimeInterval(2)
        let sound = try await library.beginSound(at: soundStart)
        let writer = try SoundFileWriter(url: library.location.soundURL(relativePath: sound.relativePath))
        let tone = Self.tone(sampleCount: Self.rate)
        for second in 0..<4 {
            try await writer.append(second < 2 ? [.system: tone] : [.system: tone, .microphone: tone])
        }
        let byteCount = await writer.finish()
        try await library.endSound(id: sound.id, at: soundStart.addingTimeInterval(4), byteCount: byteCount)

        func level(_ samples: [Float], seconds: ClosedRange<Double>) -> Float {
            let range = Int(seconds.lowerBound * Double(Self.rate))..<Int(seconds.upperBound * Double(Self.rate))
            return (samples[range].reduce(0) { $0 + $1 * $1 } / Float(range.count)).squareRoot()
        }
        let excluded = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        let source = LibrarySound(library: library) { excluded.withLock { $0 } }
        let samples = try #require(await source.block(block))
        #expect(samples.count == PlaybackTime.blockLength)
        // Nothing before the recording and after it; one track, then the two added together.
        #expect(level(samples, seconds: 0.5...1.5) < 0.01)
        #expect(abs(level(samples, seconds: 2.5...3.5) - 0.35) < 0.07)
        #expect(abs(level(samples, seconds: 4.5...5.5) - 0.7) < 0.14)
        #expect(level(samples, seconds: 6.5...10) < 0.01)
        // A block in which nothing was recorded holds nothing.
        #expect(await source.block(block + 2) == nil)
        #expect(await source.block(block - 2) == nil)

        // An app played sound in the recording's second second. Once it is excluded,
        // nothing of that stretch is heard, on either track; the rest is.
        let deviceID = try await library.deviceID(identifier: "test-device", model: "Test")
        _ = try await library.insert(SpanRecord(
            kind: AudioStateSource.outputUseKind, deviceID: deviceID, startDate: soundStart.addingTimeInterval(1),
            endDate: soundStart.addingTimeInterval(2), resolution: 0, identifier: "com.example.player.helper", value: "{}", source: "test"
        ))
        #expect(level(try #require(await source.block(block)), seconds: 3.1...3.9) > 0.3)
        excluded.withLock { $0 = ["com.example.player"] }
        let without = try #require(await source.block(block))
        #expect(level(without, seconds: 3.01...3.99) == 0)
        #expect(level(without, seconds: 2.2...2.9) > 0.3)
        #expect(level(without, seconds: 4.1...5.5) > 0.3)
    }

    /// Plays the sounds of a library into files, as the app plays them: each sound at its
    /// own speed, scrolled through at other speeds, forward and backward, and the first
    /// one through the engine. For measuring and listening without a sound from the Mac.
    ///
    /// Set `TEST_RUNNER_PLAYBACK_LIBRARY_DIRECTORY` to a copy of a library's folder (it is
    /// opened as a library) and `TEST_RUNNER_PLAYBACK_OUTPUT_DIRECTORY` to the folder for
    /// the files, `<sound>-<speed>.wav`; `TEST_RUNNER_PLAYBACK_SPEEDS` names the speeds
    /// ("1,2,4,-1" when not set).
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["PLAYBACK_LIBRARY_DIRECTORY"] != nil))
    func aLibrarysSoundsPlayedIntoFiles() async throws {
        let environment = ProcessInfo.processInfo.environment
        let folder = URL(filePath: try #require(environment["PLAYBACK_OUTPUT_DIRECTORY"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = try Library(location: LibraryLocation(directory: URL(filePath: try #require(environment["PLAYBACK_LIBRARY_DIRECTORY"]))))
        let speeds = (environment["PLAYBACK_SPEEDS"] ?? "1,2,4,-1").split(separator: ",").compactMap { Double($0) }
        let source = LibrarySound(library: library) { [] }
        let hop = TimeStretcher(sampleRate: Self.rate).hop
        var isFirst = true
        for sound in try await library.sounds(from: .distantPast, to: .distantFuture) {
            guard let end = sound.endDate, end.timeIntervalSince(sound.startDate) >= 2 else { continue }
            for speed in speeds {
                let output = HeldOutput()
                let player = SoundPlayer(source: source, output: output)
                let origin = speed < 0 ? end : sound.startDate
                await player.perform(.start(at: origin, limit: end))
                var passed = 0.0
                let length = end.timeIntervalSince(sound.startDate)
                while passed < length {
                    // The playhead as a scroll at this speed moves it, a hop at a time; at
                    // the sound's own speed nobody moves it.
                    if speed != 1 { await player.perform(.scrub(to: origin.addingTimeInterval(passed * (speed < 0 ? -1 : 1)), limit: end)) }
                    let before = output.samples.count
                    output.hear(hop)
                    await player.fill()
                    await Task.yield()
                    passed += abs(speed) * Double(output.samples.count - before) / Double(Self.rate)
                }
                try Self.write(output.samples, rate: Double(Self.rate), to: folder.appending(path: "\(sound.id)-\(speed.formatted()).wav"))
                await player.perform(.stop)
            }
            if isFirst {
                // The same sound through the engine, at a device's rate.
                isFirst = false
                let engine = EngineSoundOutput(destination: .rendering(sampleRate: 48_000))
                let player = SoundPlayer(source: source, output: engine)
                await player.perform(.start(at: sound.startDate, limit: end))
                var rendered: [Float] = []
                while Double(rendered.count) / 48_000 < end.timeIntervalSince(sound.startDate) {
                    await player.fill()
                    rendered += try engine.render(frameCount: 3 * hop)
                }
                try Self.write(rendered, rate: 48_000, to: folder.appending(path: "\(sound.id)-engine.wav"))
                await player.perform(.stop)
            }
        }
    }

    private static func write(_ samples: [Float], rate: Double, to url: URL) throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard !samples.isEmpty else { return }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData?[0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }

    // MARK: What is played is not recorded

    @Test func theRecordingOfTheMacsSoundAlwaysLeavesOutThisAppsOwnProcess() {
        let own = AudioProcess.Owner(processID: 501, bundleID: "com.example.recorder")
        let other = AudioProcess.Owner(processID: 502, bundleID: "com.example.music")
        let helper = AudioProcess.Owner(processID: 503, bundleID: "com.example.calls.helper")
        // With no app excluded, and whatever is excluded.
        #expect(AudioProcess.isLeftOut(own, ownProcessID: 501, excluding: []))
        #expect(AudioProcess.isLeftOut(own, ownProcessID: 501, excluding: ["com.example.calls"]))
        #expect(!AudioProcess.isLeftOut(other, ownProcessID: 501, excluding: ["com.example.calls"]))
        #expect(AudioProcess.isLeftOut(helper, ownProcessID: 501, excluding: ["com.example.calls"]))
        #expect(!AudioProcess.isLeftOut(helper, ownProcessID: 501, excluding: []))
    }
}
