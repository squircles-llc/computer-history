import AVFAudio
import Foundation
import os
import QuartzCore
import Synchronization
import Testing
@testable import App

/// Playing recorded sound back: the player with its source and output, what it does while
/// the timeline moves and when it rests, how it reads the sound, what the library gives it,
/// and that what is played is not recorded again. Nothing here makes a sound.
@Suite(.temporaryFolder) struct PlaybackTests {
    private static let rate = SoundTrack.sampleRate

    /// A tone of 220 Hz at half of full scale.
    private static func tone(sampleCount: Int) -> [Float] {
        (0..<sampleCount).map { Float(sin(Double($0) * 2 * .pi * 220 / Double(rate)) * 0.5) }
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

    /// A source that takes a while of a clock to read each block, as a file does, ends a
    /// reading that is cancelled, and counts the readings under way.
    private final class SlowSource: PlaybackSource {
        struct Counts {
            var underWay = 0
            var mostAtOnce = 0
            var begun = 0
            var cancelled = 0
        }

        /// The counts, apart from the source, so that they can be read after it has gone.
        final class Tally: Sendable {
            private let counts = Mutex(Counts())

            func withLock<Result: Sendable>(_ body: (inout Counts) -> Result) -> Result { counts.withLock { body(&$0) } }
        }

        let source: MemorySource
        let delay: Duration
        let clock: any Clock<Duration>
        let counts = Tally()

        init(source: MemorySource, delay: Duration, clock: any Clock<Duration>) {
            self.source = source
            self.delay = delay
            self.clock = clock
        }

        func block(_ index: Int) async -> [Float]? {
            counts.withLock {
                $0.underWay += 1
                $0.begun += 1
                $0.mostAtOnce = max($0.mostAtOnce, $0.underWay)
            }
            defer { counts.withLock { $0.underWay -= 1 } }
            do {
                try await clock.sleep(for: delay)
            } catch {
                counts.withLock { $0.cancelled += 1 }
                return nil
            }
            return await source.block(index)
        }
    }

    /// An output that keeps what it is given and hears it when the test says so.
    private final class HeldOutput: SoundOutput {
        private struct State {
            var samples: [Float] = []
            var heardCount = 0
            var isStarted = false
            var flushCount = 0
            /// How many samples were given when the output was last flushed.
            var flushedCount = 0
        }

        private let state = Mutex(State())

        func start() throws { state.withLock { $0.isStarted = true } }
        func stop() { state.withLock { $0.isStarted = false } }
        func flush() {
            state.withLock {
                $0.heardCount = $0.samples.count
                $0.flushedCount = $0.samples.count
                $0.flushCount += 1
            }
        }
        func enqueue(_ samples: [Float]) { state.withLock { $0.samples += samples } }
        var waitingSampleCount: Int { state.withLock { $0.samples.count - $0.heardCount } }
        func heardSampleCount(at hostTime: TimeInterval) -> Double { state.withLock { Double($0.heardCount - $0.flushedCount) } }
        var samples: [Float] { state.withLock { $0.samples } }
        var isStarted: Bool { state.withLock { $0.isStarted } }
        var flushCount: Int { state.withLock { $0.flushCount } }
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
            // The player's own loop may be the one that makes the sound, and the sound
            // may wait for a block.
            await player.fill()
            try? await Task.sleep(for: .milliseconds(1))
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
        // The player's clock never moves: the test makes the sound.
        let player = SoundPlayer(source: MemorySource(first: first, samples: samples), output: output, clock: TestClock())
        #expect(player.playing(at: 0) == nil)
        await player.perform(.play(from: Self.start, until: Self.start.addingTimeInterval(2.5), turn: 1))
        #expect(output.isStarted)
        #expect(player.playing(at: 0) == SoundPlayer.Playing(date: Self.start, turn: 1))
        while output.samples.count < Self.rate * 5 / 2 {
            output.hearAll()
            await player.fill()
            try? await Task.sleep(for: .milliseconds(1))
        }
        output.hearAll()
        await player.fill()

        let heard = output.samples
        let fade = PlaybackTime.fadeLength
        // After the fade-in, the sound as recorded with the silence at its length, up to
        // the limit and no further.
        #expect(heard.count == Self.rate * 5 / 2)
        #expect(zip(heard[fade...], samples[fade...]).allSatisfy { $0 == $1 })
        #expect(abs(heard[0]) < 0.01)
        // The moment heard is the limit, and stays there.
        #expect(player.playing(at: 0) == SoundPlayer.Playing(date: Self.start.addingTimeInterval(2.5), turn: 1, hasEnded: true))

        await player.perform(.stop)
        for _ in 0..<SoundPlayer.turnsBeforeStop { await player.turn() }
        #expect(!output.isStarted)
    }

    @Test(.timeLimit(.minutes(1))) func stoppingLetsTheFadeBeHeardBeforeTheOutputStops() async throws {
        let tone = Self.tone(sampleCount: 5 * Self.rate)
        let output = HeldOutput()
        let player = SoundPlayer(source: MemorySource(first: Int(PlaybackTime.sample(at: Self.start)), samples: tone), output: output, clock: TestClock())
        await player.perform(.play(from: Self.start, until: Self.start.addingTimeInterval(5), turn: 1))
        await Self.play(player, into: output, seconds: 0.5)
        #expect(output.waitingSampleCount > 0)

        // Sound waits: it is let go of with its fade, and the output stays started until
        // nothing has waited in it for `turnsBeforeStop` turns of the loop in a row.
        await player.perform(.stop)
        #expect(output.flushCount == 1)
        #expect(output.isStarted)
        #expect(player.playing(at: 0) == nil)
        await player.turn()
        #expect(output.isStarted)
        // The fade is still waiting: the count starts over.
        output.enqueue([Float](repeating: 0, count: PlaybackTime.fadeLength))
        for _ in 0..<SoundPlayer.turnsBeforeStop { await player.turn() }
        #expect(output.isStarted)
        output.hearAll()
        for _ in 1..<SoundPlayer.turnsBeforeStop {
            await player.turn()
            #expect(output.isStarted)
        }
        await player.turn()
        #expect(!output.isStarted)

        // An output that never says it is empty is stopped all the same.
        await player.perform(.play(from: Self.start, until: Self.start.addingTimeInterval(5), turn: 2))
        await Self.play(player, into: output, seconds: 0.2)
        await player.perform(.stop)
        output.enqueue([Float](repeating: 0, count: 1))
        for _ in 1..<SoundPlayer.stopTurnLimit { await player.turn() }
        #expect(output.isStarted)
        await player.turn()
        #expect(!output.isStarted)

        // A play while the output stops keeps it.
        await player.perform(.play(from: Self.start, until: Self.start.addingTimeInterval(5), turn: 3))
        await Self.play(player, into: output, seconds: 0.2)
        await player.perform(.stop)
        await player.perform(.play(from: Self.start, until: Self.start.addingTimeInterval(5), turn: 4))
        for _ in 0...SoundPlayer.turnsBeforeStop { output.hearAll(); await player.turn() }
        #expect(output.isStarted)
        #expect(player.playing(at: 0)?.turn == 4)
        await player.perform(.stop)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [0, 3, 30])
    func soundAcrossBlocksThatTakeTimeToReadIsPlayedAsRecorded(milliseconds: Int) async {
        // Forty seconds of noise from a block's edge on: three blocks, each read before
        // the sound comes to it, one at a time, while the player's own loop asks for
        // sound as well.
        var generator = SystemRandomNumberGenerator()
        let samples = (0..<(40 * Self.rate)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
        let first = Int(PlaybackTime.sample(at: Self.start))
        let output = HeldOutput()
        let source = SlowSource(source: MemorySource(first: first, samples: samples), delay: .milliseconds(milliseconds), clock: ContinuousClock())
        let player = SoundPlayer(source: source, output: output, clock: ContinuousClock())
        await player.perform(.play(from: Self.start, until: Self.start.addingTimeInterval(40), turn: 1))
        await Self.play(player, into: output, seconds: 39)
        let heard = output.samples
        let fade = PlaybackTime.fadeLength
        let wrong = zip(heard[fade..<(39 * Self.rate)], samples[fade...]).enumerated().first { $1.0 != $1.1 }?.offset
        #expect(wrong == nil)
        #expect(source.counts.withLock { $0.mostAtOnce } == 1)
        await player.perform(.stop)
    }

    @Test(.timeLimit(.minutes(1))) func nothingIsHeardWhileTheTimelineMovesAndTheSoundGoesOnFromWhereItRests() async throws {
        let tone = Self.tone(sampleCount: 20 * Self.rate)
        let first = Int(PlaybackTime.sample(at: Self.start))
        let output = HeldOutput()
        let player = SoundPlayer(source: MemorySource(first: first, samples: tone), output: output, clock: TestClock())
        let limit = Self.start.addingTimeInterval(20)
        await player.perform(.play(from: Self.start, until: limit, turn: 1))
        await Self.play(player, into: output, seconds: 0.5)
        let before = try #require(player.playing(at: 0))
        // The moment heard: what was made less what still waits, which is at most the lead.
        #expect(abs(before.date.timeIntervalSince(Self.start) - 0.5) <= SoundPlayer.lead + 0.05)

        // The user begins to move the timeline: what waited is not heard, nothing more
        // is made, and the player says that nothing plays, so nothing moves the timeline.
        output.hear(0)
        await player.fill()
        #expect(output.waitingSampleCount > 0)
        await player.perform(.pause)
        #expect(output.waitingSampleCount == 0)
        #expect(output.flushCount == 1)
        #expect(output.isStarted)
        let made = output.samples.count
        for _ in 0..<20 {
            output.hearAll()
            await player.fill()
        }
        #expect(output.samples.count == made)
        #expect(player.playing(at: 0) == nil)

        // The timeline rests fifteen seconds on: the sound goes on from there, faded in.
        await player.perform(.play(from: Self.start.addingTimeInterval(15), until: limit, turn: 2))
        #expect(player.playing(at: 0) == SoundPlayer.Playing(date: Self.start.addingTimeInterval(15), turn: 2))
        await Self.play(player, into: output, seconds: 0.5)
        let after = try #require(player.playing(at: 0))
        #expect(after.turn == 2)
        #expect(abs(after.date.timeIntervalSince(Self.start) - 15.5) < 0.2)
        let hop = SoundPlayer.hop
        #expect(abs(output.samples[made]) < 0.01)
        #expect(zip(output.samples[(made + hop)..<(made + 4 * hop)], tone[(15 * Self.rate + hop)...]).allSatisfy { $0 == $1 })

        // A jump while the sound plays: it goes on from the new place at once.
        await player.perform(.play(from: Self.start.addingTimeInterval(5), until: limit, turn: 3))
        await Self.play(player, into: output, seconds: 0.5)
        let jumped = try #require(player.playing(at: 0))
        #expect(jumped.turn == 3)
        #expect(abs(jumped.date.timeIntervalSince(Self.start) - 5.5) < 0.2)
        await player.perform(.stop)
        #expect(player.playing(at: 0) == nil)
    }

    @Test func theMomentHeardIsWhereTheSoundBeganPlusWhatTheOutputHasHeard() {
        // A sound from the line's first sample on, ten seconds long.
        func moment(_ heard: Double) -> TimeInterval {
            SoundPlayer.moment(heardSampleCount: heard, from: 0, until: 10 * Self.rate).timeIntervalSinceReferenceDate
        }
        #expect(moment(0) == 0)
        // A sample is 1/16,000 s, and a part of a sample its part of that.
        #expect(moment(1) == 1.0 / 16_000)
        #expect(moment(4_000.5) == 4_000.5 / 16_000)
        #expect(moment(Double(Self.rate)) == 1)
        // The sound ends at its limit, whatever the output has counted since.
        #expect(moment(Double(10 * Self.rate)) == 10)
        #expect(moment(Double(11 * Self.rate)) == 10)
        #expect(moment(-5) == 0)
        // From a moment of the recording on: that moment's sample plus what was heard.
        let start = Int(PlaybackTime.sample(at: Self.start))
        #expect(SoundPlayer.moment(heardSampleCount: 8_000, from: start, until: start + Self.rate) == Self.start.addingTimeInterval(0.5))
    }

    @Test(.timeLimit(.minutes(1))) func theMomentHeardFollowsTheOutputsCountAndStandsStillWhileABlockIsRead() async throws {
        let tone = Self.tone(sampleCount: 4 * Self.rate)
        let first = Int(PlaybackTime.sample(at: Self.start))
        let output = HeldOutput()
        let clock = TestClock()
        let source = SlowSource(source: MemorySource(first: first, samples: tone), delay: .milliseconds(150), clock: clock)
        let player = SoundPlayer(source: source, output: output, clock: TestClock())
        await player.perform(.play(from: Self.start, until: Self.start.addingTimeInterval(4), turn: 7))
        // The block is not read yet: nothing was given, and the moment is where the sound begins.
        #expect(output.samples.isEmpty)
        output.hearAll()
        #expect(player.playing(at: 0) == SoundPlayer.Playing(date: Self.start, turn: 7))
        // The block is read, and the player gives its sound at once, a hop at a time, until
        // the sound it was ahead of the output is given.
        await clock.advance(by: .milliseconds(150))
        while output.samples.count < Int(SoundPlayer.lead * Double(Self.rate)) { try await Task.sleep(for: .milliseconds(1)) }
        // Of what was given, the output has heard 480 samples: 30 ms.
        output.hear(480)
        #expect(player.playing(at: 0) == SoundPlayer.Playing(date: Self.start.addingTimeInterval(0.03), turn: 7))
        output.hear(1)
        #expect(player.playing(at: 0)?.date == Self.start.addingTimeInterval(481.0 / 16_000))
        await player.perform(.stop)
    }

    /// What a user did when the app stopped: the recording played while the timeline
    /// was scrolled and zoomed fast, both ways, across many blocks of sound. However the
    /// commands come, one block is read at a time, the readings no longer wanted end,
    /// and nothing is left when the player stops and goes.
    @Test(.timeLimit(.minutes(1))) func movingFastThroughManyBlocksReadsOneBlockAtATimeAndLeavesNothingBehind() async throws {
        let tone = Self.tone(sampleCount: 2 * Self.rate)
        let first = Int(PlaybackTime.sample(at: Self.start))
        var output: HeldOutput? = HeldOutput()
        var source: SlowSource? = SlowSource(source: MemorySource(first: first, samples: tone), delay: .milliseconds(4), clock: ContinuousClock())
        var player: SoundPlayer? = SoundPlayer(source: try #require(source), output: try #require(output), clock: ContinuousClock())
        let counts = try #require(source).counts
        weak let weakOutput = output, weakSource = source, weakPlayer = player
        let limit = Self.start.addingTimeInterval(7200)
        var generator = SystemRandomNumberGenerator()
        var turn = 0
        for step in 0..<600 {
            // A scroll passes minutes of the timeline between two events, forward and
            // back; now and then it rests, or the user jumps.
            let moment = Self.start.addingTimeInterval(Double.random(in: 0..<7000, using: &generator))
            switch step % 5 {
            case 0, 1, 2:
                turn += 1
                player?.send(.play(from: moment, until: limit, turn: turn))
            case 3: await player?.fill()
            default: player?.send(.pause)
            }
            output?.hearAll()
            if step % 50 == 0 { try await Task.sleep(for: .milliseconds(10)) }
        }
        player?.send(.stop)
        // The commands are performed in their order; the last one stops the output.
        while output?.isStarted == true || (source?.counts.withLock { $0.underWay } ?? 0) > 0 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(player?.playing(at: 0) == nil)
        let seen = counts.withLock { $0 }
        #expect(seen.mostAtOnce == 1)
        #expect(seen.begun > 1)
        #expect(seen.underWay == 0)

        player = nil
        source = nil
        output = nil
        // The player's tasks let go of it when they find it stopped; the test's time limit
        // ends a wait for one that never does.
        while weakPlayer != nil || weakSource != nil || weakOutput != nil { try await Task.sleep(for: .milliseconds(5)) }
        // Nothing more was read once the player had stopped, and nothing is left that could read.
        #expect(counts.withLock { $0.begun } == seen.begun)
    }

    /// The reader of sound files waits for each piece of sound inside a call. Many
    /// readings at once, more than the Mac has cores, all end.
    @Test(.timeLimit(.minutes(2))) func manyReadingsOfASoundFileAtOnceAllEnd() async throws {
        let url = TemporaryFolder.current.appending(path: "PlaybackTests-\(UUID().uuidString).m4a")
        let writer = try await SoundFileWriter(url: url)
        let tone = Self.tone(sampleCount: Self.rate)
        for _ in 0..<40 { try await writer.append([.system: tone, .microphone: tone]) }
        _ = await writer.finish()

        let count = 3 * ProcessInfo.processInfo.activeProcessorCount
        let lengths = try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<count {
                group.addTask(priority: .userInitiated) {
                    try await SoundFileReader.samples(
                        of: index % 2 == 0 ? .system : .microphone, in: url, from: (index % 20) * Self.rate, limit: 16 * Self.rate
                    ).count
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(lengths == [Int](repeating: 16 * Self.rate, count: count))
    }

    @Test(.timeLimit(.minutes(1))) func aReadingOfASoundFileThatIsCancelledEnds() async throws {
        let url = TemporaryFolder.current.appending(path: "PlaybackTests-\(UUID().uuidString).m4a")
        let writer = try await SoundFileWriter(url: url)
        let tone = Self.tone(sampleCount: Self.rate)
        for _ in 0..<120 { try await writer.append([.system: tone]) }
        _ = await writer.finish()
        let reading = Task { try await SoundFileReader.samples(of: .system, in: url) }
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await reading.value }
    }

    /// The largest step between two samples in a row: a click is a step far larger than the
    /// sound's own.
    private static func largestStep(_ samples: ArraySlice<Float>) -> Float {
        zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    }

    @Test(.timeLimit(.minutes(1))) func soundLetGoOfFadesOutInsteadOfStoppingAtOnce() throws {
        // A tone at full scale through the engine at a device's rate; the output lets go of it
        // in the middle of a wave, where the tone is near its peak.
        let rate = 48_000.0
        let output = EngineSoundOutput(destination: .rendering(sampleRate: rate))
        try output.start()
        let tone = Self.tone(sampleCount: Self.rate).map { $0 * 2 }
        output.enqueue(tone)
        let before = try output.render(frameCount: 4_800 + 27)
        #expect(abs(try #require(before.last)) > 0.3)
        output.flush()
        let after = try output.render(frameCount: 4_800)
        let sound = before + after
        // The sound's own largest step, at 220 Hz: 2π × 220 / 48,000 of full scale.
        let toneStep = Self.largestStep(before[1_000...])
        #expect(toneStep < 0.035)
        // Across the cut and the fade, no step is much larger than the tone's own (a cut near
        // the peak is a step of about 1), and the sound has come to silence within the fade,
        // which is 10 ms, 480 samples at this rate, and the converter's few samples.
        let cut = before.count
        #expect(Self.largestStep(sound[(cut - 100)..<(cut + 1_000)]) <= toneStep * 1.2)
        let fade = Int(rate) * PlaybackTime.fadeLength / Self.rate
        #expect(after[(fade + 100)...].allSatisfy { abs($0) < 1e-4 })
        // Its level falls through the fade.
        let first = after[0..<(fade / 2)].map { abs($0) }.max() ?? 0
        let second = after[(fade / 2)..<fade].map { abs($0) }.max() ?? 0
        #expect(first > second)
        #expect(first > 0.3)
    }

    @Test(.timeLimit(.minutes(1))) func theEnginePlaysWhatItIsGivenAndCountsWhatWasHeard() throws {
        // The engine as the app uses it, except that it renders at 48 kHz into memory
        // where the app's plays on a device.
        let output = EngineSoundOutput(destination: .rendering(sampleRate: 48_000))
        #expect(output.waitingSampleCount == .max)
        try output.start()
        #expect(output.waitingSampleCount == 0)
        #expect(output.heardSampleCount(at: 0) == 0)
        let tone = Self.tone(sampleCount: Self.rate)
        for start in stride(from: 0, to: tone.count, by: 400) { output.enqueue(Array(tone[start..<(start + 400)])) }
        #expect(output.waitingSampleCount == Self.rate)
        #expect(output.heardSampleCount(at: 0) == 0)

        // Half of it is heard: half of it still waits. The first render plays it, less the
        // mixer's conversion, which takes a few samples ahead.
        var rendered = try output.render(frameCount: 24_000)
        #expect(try #require(rendered.firstIndex { abs($0) > 0.1 }) < 100)
        #expect(abs(output.waitingSampleCount - Self.rate / 2) <= 100)
        #expect(abs(output.heardSampleCount(at: 0) - Double(Self.rate / 2)) <= 100)
        rendered += try output.render(frameCount: 30_000)
        #expect(output.waitingSampleCount == 0)
        // No more is heard than was given, however long the engine goes on.
        #expect(output.heardSampleCount(at: 0) == Double(Self.rate))
        // The second of the tone, at the device's rate, at its pitch and level, then silence.
        let body = Array(rendered[4_800..<43_200])
        let crossings = zip(body, body.dropFirst()).count { $0 < 0 && $1 >= 0 }
        #expect(abs(Double(crossings) / 0.8 - 220) < 3)
        let level = (body.reduce(0) { $0 + $1 * $1 } / Float(body.count)).squareRoot()
        #expect(abs(level - 0.354) < 0.02)
        #expect(rendered[50_000...].allSatisfy { abs($0) < 1e-4 })

        // What waits is let go of but for its fade, and the engine goes on with what it is
        // given next.
        output.enqueue(tone)
        #expect(output.waitingSampleCount == Self.rate)
        output.flush()
        #expect(output.waitingSampleCount == PlaybackTime.fadeLength)
        #expect(output.heardSampleCount(at: 0) == 0)
        let faded = try output.render(frameCount: 4_800)
        #expect(output.waitingSampleCount == 0)
        #expect(faded[1_000...].allSatisfy { abs($0) < 1e-4 })
        // The fade is not of the sound given after it, and neither is the silence the engine
        // made meanwhile.
        #expect(output.heardSampleCount(at: 0) == 0)
        output.enqueue(Array(tone[..<8_000]))
        #expect(output.waitingSampleCount == 8_000)
        #expect(output.heardSampleCount(at: 0) == 0)
        // Sound given while none waits is played by the next render.
        let after = try output.render(frameCount: 30_000)
        #expect(output.waitingSampleCount == 0)
        #expect(output.heardSampleCount(at: 0) == 8_000)
        #expect(try #require(after.firstIndex { abs($0) > 0.1 }) < 100)
        #expect(after[100..<24_000].contains { abs($0) > 0.3 })
        #expect(after[24_200...].allSatisfy { abs($0) < 1e-4 })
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
        // Between two renders the count goes on with the host's clock: read every 2 ms, it
        // never stands still for the 10 ms between renders, and never goes back.
        var counts: [Double] = []
        while output.waitingSampleCount > 0, ContinuousClock.now - started < .seconds(5) {
            counts.append(output.heardSampleCount(at: CACurrentMediaTime()))
            try await Task.sleep(for: .milliseconds(2))
        }
        let moving = counts.filter { $0 > 0 && $0 < Double(Self.rate / 2) }
        #expect(zip(moving, moving.dropFirst()).allSatisfy { $1 > $0 })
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
        let writer = try await SoundFileWriter(url: library.location.soundURL(relativePath: sound.relativePath))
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

        // An app played sound in the recording's second second, through a process of
        // another bundle that worked for it. Once the app is excluded, nothing of that
        // stretch is heard, on either track; the rest is.
        let deviceID = try await library.deviceID(identifier: "test-device", model: "Test")
        _ = try await library.insert(SpanRecord(
            kind: AudioStateSource.outputUseKind, deviceID: deviceID, startDate: soundStart.addingTimeInterval(1),
            endDate: soundStart.addingTimeInterval(2), resolution: 0, identifier: "com.example.engine.GPU",
            value: #"{"bundleID":"com.example.player","processName":"com.example.engine.GPU"}"#, source: "test"
        ))
        #expect(level(try #require(await source.block(block)), seconds: 3.1...3.9) > 0.3)
        // Excluding the process's own bundle leaves it heard: the app is what is excluded.
        excluded.withLock { $0 = ["com.example.engine.GPU"] }
        #expect(level(try #require(await source.block(block)), seconds: 3.1...3.9) > 0.3)
        excluded.withLock { $0 = ["com.example.player"] }
        let without = try #require(await source.block(block))
        #expect(level(without, seconds: 3.01...3.99) == 0)
        #expect(level(without, seconds: 2.2...2.9) > 0.3)
        #expect(level(without, seconds: 4.1...5.5) > 0.3)
    }

    /// Plays the sounds of a library into files, as the app plays them: each sound from
    /// its start to its end, and the first one through the engine as well. For measuring
    /// and listening without a sound from the Mac.
    ///
    /// Set `TEST_RUNNER_PLAYBACK_LIBRARY_DIRECTORY` to a copy of a library's folder (it is
    /// opened as a library) and `TEST_RUNNER_PLAYBACK_OUTPUT_DIRECTORY` to the folder for
    /// the files, `<sound>.wav` and `<sound>-engine.wav`.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["PLAYBACK_LIBRARY_DIRECTORY"] != nil))
    func aLibrarysSoundsPlayedIntoFiles() async throws {
        let environment = ProcessInfo.processInfo.environment
        let folder = URL(filePath: try #require(environment["PLAYBACK_OUTPUT_DIRECTORY"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = try Library(location: LibraryLocation(directory: URL(filePath: try #require(environment["PLAYBACK_LIBRARY_DIRECTORY"]))))
        let source = LibrarySound(library: library) { [] }
        var isFirst = true
        for sound in try await library.sounds(from: .distantPast, to: .distantFuture) {
            guard let end = sound.endDate, end.timeIntervalSince(sound.startDate) >= 2 else { continue }
            let length = end.timeIntervalSince(sound.startDate)
            let output = HeldOutput()
            let player = SoundPlayer(source: source, output: output, clock: ContinuousClock())
            await player.perform(.play(from: sound.startDate, until: end, turn: 1))
            func isPlaying(_ player: SoundPlayer) -> Bool { player.playing(at: 0)?.hasEnded == false }
            while isPlaying(player) {
                output.hearAll()
                await player.fill()
                try await Task.sleep(for: .milliseconds(1))
            }
            try Self.write(output.samples, rate: Double(Self.rate), to: folder.appending(path: "\(sound.id).wav"))
            await player.perform(.stop)
            if isFirst {
                // The same sound through the engine, at a device's rate.
                isFirst = false
                let engine = EngineSoundOutput(destination: .rendering(sampleRate: 48_000))
                let player = SoundPlayer(source: source, output: engine, clock: ContinuousClock())
                await player.perform(.play(from: sound.startDate, until: end, turn: 1))
                var rendered: [Float] = []
                while Double(rendered.count) / 48_000 < length {
                    await player.fill()
                    // While the sound waits for a block, the engine is not asked for silence in its place.
                    if engine.waitingSampleCount == 0, isPlaying(player) {
                        try await Task.sleep(for: .milliseconds(1))
                        continue
                    }
                    rendered += try engine.render(frameCount: 3 * SoundPlayer.hop)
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

    @Test func theRecordingOfTheMacsSoundAlwaysLeavesOutThisAppsOwnProcesses() {
        let own = AudioProcess.Owner(processID: 501, bundleID: "com.example.recorder", app: .init(processID: 501, bundleID: "com.example.recorder"))
        let ownHelper = AudioProcess.Owner(processID: 510, bundleID: "com.example.engine.GPU", app: .init(processID: 501, bundleID: "com.example.recorder"))
        let other = AudioProcess.Owner(processID: 502, bundleID: "com.example.music", app: .init(processID: 502, bundleID: "com.example.music"))
        // With no app excluded, and whatever is excluded.
        for excluded in [ExcludedApps.none, ExcludedApps(["com.example.calls"], counterparts: { _ in [] })] {
            #expect(AudioProcess.isLeftOut(own, ownProcessID: 501, excluding: excluded))
            #expect(AudioProcess.isLeftOut(ownHelper, ownProcessID: 501, excluding: excluded))
            #expect(!AudioProcess.isLeftOut(other, ownProcessID: 501, excluding: excluded))
        }
    }

    @Test func theSoundOfAProcessIsLeftOutByTheAppItWorksFor() {
        // A web page's sound, played by the web engine's process for the browser.
        let page = AudioProcess.Owner(processID: 503, bundleID: "com.example.engine.GPU", app: .init(processID: 504, bundleID: "com.example.browser"))
        #expect(AudioProcess.isLeftOut(page, ownProcessID: 501, excluding: ExcludedApps(["com.example.Browser"], counterparts: { _ in [] })))
        #expect(!AudioProcess.isLeftOut(page, ownProcessID: 501, excluding: ExcludedApps(["com.example.engine.GPU"], counterparts: { _ in [] })))
        #expect(!AudioProcess.isLeftOut(page, ownProcessID: 501, excluding: .none))
        // A helper is the app it works for, not the app its identifier begins with.
        let helper = AudioProcess.Owner(processID: 505, bundleID: "com.example.calls.helper", app: .init(processID: 506, bundleID: "com.example.other"))
        #expect(!AudioProcess.isLeftOut(helper, ownProcessID: 501, excluding: ExcludedApps(["com.example.calls"], counterparts: { _ in [] })))
        // A process that works for no app is left out by nothing but this app.
        let daemon = AudioProcess.Owner(processID: 507, bundleID: "com.example.daemon", app: .init(processID: 507, bundleID: nil))
        #expect(!AudioProcess.isLeftOut(daemon, ownProcessID: 501, excluding: ExcludedApps(["com.example.daemon"], counterparts: { _ in [] })))
    }

    @Test func anAppIsTheBundleOfItsMainExecutable() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        func bundle(_ name: String, _ identifier: String) throws -> URL {
            let contents = folder.appending(path: name).appending(path: "Contents")
            try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0)
                .write(to: contents.appending(path: "Info.plist"))
            return contents
        }
        let app = try bundle("Browser.app", "com.example.browser")
        let service = try bundle("Engine.xpc", "com.example.engine.GPU")
        #expect(ResponsibleApp.appBundleID(ofExecutable: app.appending(path: "MacOS/Browser").path) == "com.example.browser")
        // An XPC service, a program elsewhere in an app and one in no bundle are no app.
        #expect(ResponsibleApp.appBundleID(ofExecutable: service.appending(path: "MacOS/Engine").path) == nil)
        #expect(ResponsibleApp.appBundleID(ofExecutable: app.appending(path: "Resources/tool").path) == nil)
        #expect(ResponsibleApp.appBundleID(ofExecutable: folder.appending(path: "daemon").path) == nil)
    }
}
