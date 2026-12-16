import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import App

/// The parts of sound capture that do not need a device: when a recording begins and ends,
/// how sources are lined up in time, which microphones are chosen, and the file format.
@Suite(.temporaryFolder) struct SoundTests {
    /// One second of noise at `noise`, with a burst of `burst` in its middle when given.
    private func second(noise: Float, burst: Float? = nil) -> [Float] {
        var samples = (0..<SoundTrack.sampleRate).map { _ in Float.random(in: -noise...noise) }
        if let burst {
            for index in 6000..<9000 { samples[index] = Float(sin(Double(index) * 0.2)) * burst }
        }
        return samples
    }

    @Test func aRecordingBeginsWithSoundAndEndsAfterThirtySilentSeconds() {
        var gate = SoundGate()
        // A quiet room: its noise is the floor, and stays below sound.
        for _ in 0..<5 { #expect(gate.decide(second(noise: 0.003)) == .skip) }
        // Speech that is quiet in absolute terms still rises well above the room.
        #expect(gate.decide(second(noise: 0.003, burst: 0.02)) == .begin)
        // A pause shorter than the limit keeps the recording whole.
        for _ in 0..<(SoundGate.silentSecondsToEnd - 1) { #expect(gate.decide(second(noise: 0.003)) == .keep) }
        #expect(gate.decide(second(noise: 0.003, burst: 0.3)) == .keep)
        for _ in 0..<(SoundGate.silentSecondsToEnd - 1) { #expect(gate.decide(second(noise: 0.003)) == .keep) }
        #expect(gate.decide(second(noise: 0.003)) == .end)
        #expect(gate.decide(second(noise: 0.003)) == .skip)
        // Digital silence is never sound, and anything above it is.
        var silent = SoundGate()
        #expect(silent.decide(second(noise: 0)) == .skip)
        #expect(silent.decide(second(noise: 0, burst: 0.01)) == .begin)
        gate.reset()
        #expect(!gate.isRecording)
    }

    @Test func aMicrophoneThatStartsWithinASecondDoesNotOpenTheGate() {
        var gate = SoundGate()
        let rate = SoundTrack.sampleRate
        // The microphone starts half way through the second: before it, nothing came, held as
        // zeros. Those are not the room's level, so room noise after it is not sound.
        var first = second(noise: 0.003)
        first.replaceSubrange(0..<(rate / 2), with: repeatElement(0, count: rate / 2))
        #expect(gate.decide(first, heard: [(rate / 2)..<rate]) == .skip)
        for _ in 0..<5 { #expect(gate.decide(second(noise: 0.003)) == .skip) }
        // A second that nothing was heard in is not measured at all.
        #expect(gate.decide([Float](repeating: 0, count: rate), heard: []) == .skip)
        #expect(gate.decide(second(noise: 0.003)) == .skip)
        #expect(gate.decide(second(noise: 0.003, burst: 0.02)) == .begin)
    }

    @Test(.timeLimit(.minutes(1))) func aRecordingKeepsTheSecondBeforeItsSound() async throws {
        let directory = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        // Three seconds of a quiet room, then sound.
        _ = try await Self.feed(recorder, seconds: 6, from: start) { source, time in
            time < 3 ? (source == Self.player ? 0 : 0.002) : Self.syllables(at: time)
        }
        await recorder.stop()
        let sounds = try await library.soundsAwaitingText(limit: 10)
        #expect(sounds.count == 2)
        for sound in sounds {
            let duration = (sound.endDate ?? sound.startDate).timeIntervalSince(sound.startDate)
            #expect(duration >= 3.9 && duration <= 4.1)
        }
    }

    @Test func louderNoiseIsNotSound() {
        var gate = SoundGate()
        // Noise that is loud but steady stays at its own floor.
        for _ in 0..<10 { #expect(gate.decide(second(noise: 0.08)) == .skip) }
    }

    @Test func aTimelineKeepsEachSampleAtItsTime() {
        var timeline = SoundTimeline(start: 100)
        timeline.place([1, 2, 3], at: 100)
        // Samples after a gap follow silence; samples that overlap are dropped.
        timeline.place([4, 5], at: 105)
        timeline.place([9, 6], at: 106)
        #expect(timeline.end == 108)
        let first = timeline.take(upTo: 104)
        #expect(first.samples == [1, 2, 3, 0] && first.heard == [100..<103])
        // Taking past what came gives silence for the rest, and says where samples came.
        let second = timeline.take(upTo: 110)
        #expect(second.samples == [0, 4, 5, 6, 0, 0] && second.heard == [105..<108])
        #expect(timeline.start == 110)
        timeline.place([7], at: 115)
        timeline.skip(to: 113)
        let third = timeline.take(upTo: 116)
        #expect(third.samples == [0, 0, 7] && third.heard == [115..<116])
    }

    @Test(arguments: [48_000.0, 44_100.0])
    func theResamplerGivesEverySampleOfAStream(rate: Double) throws {
        let resampler = try #require(SoundResampler(inputRate: rate))
        // A tone of exactly one second, in buffers of 10 ms as a device delivers them.
        let tone = (0..<Int(rate)).map { Float(sin(Double($0) * 2 * .pi * 440 / rate) * 0.5) }
        var resampled: [Float] = []
        for start in stride(from: 0, to: tone.count, by: Int(rate) / 100) {
            resampled += resampler.resample(Array(tone[start..<min(start + Int(rate) / 100, tone.count)]))
        }
        resampled += resampler.finish()
        #expect(resampled.count == SoundTrack.sampleRate)
        // The tone lasts to the end.
        #expect((resampled.suffix(SoundTrack.sampleRate / 500).map(abs).max() ?? 0) > 0.4)
    }

    private func device(_ uid: String) -> MicrophoneDevice {
        MicrophoneDevice(id: 1, uid: uid, name: uid, transport: "builtIn")
    }

    private func listener(_ uids: String..., excluded: Bool = false) -> MicrophoneChoice.Listener {
        MicrophoneChoice.Listener(devices: uids.map(device), isExcluded: excluded)
    }

    @Test func theMicrophonesAppsUseComeBeforeTheMacsInput() {
        let system = device("system")
        #expect(MicrophoneChoice.choose(listeners: [], systemInput: system) == .record([system]))
        #expect(MicrophoneChoice.choose(listeners: [], systemInput: nil) == .record([]))
        // Two apps on two microphones: both. The same microphone twice: once.
        let chosen = MicrophoneChoice.choose(listeners: [listener("headset"), listener("desk", "headset")], systemInput: system)
        #expect(chosen == .record([device("desk"), device("headset")]))
    }

    @Test func anExcludedAppListeningLeavesEveryMicrophoneOut() {
        let system = device("system")
        #expect(MicrophoneChoice.choose(listeners: [listener("headset", excluded: true)], systemInput: system) == .leftOut)
        // Another app on another microphone hears the same room.
        #expect(MicrophoneChoice.choose(listeners: [listener("desk"), listener("headset", excluded: true)], systemInput: system) == .leftOut)
    }

    @Test(.timeLimit(.minutes(1))) func aSoundFileHoldsItsTrackAtItsLength() async throws {
        let folder = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let url = folder.appending(path: "sound.m4a")
        let writer = try await SoundFileWriter(url: url)
        let rate = SoundTrack.sampleRate
        let tone = (0..<(rate * 3)).map { Float(sin(Double($0) * 2 * .pi * 440 / Double(rate)) * 0.5) }
        // One second at a time, as the recorder writes; silence at first.
        for second in 0..<3 {
            let slice = Array(tone[(second * rate)..<((second + 1) * rate)])
            try await writer.append(second == 0 ? [Float](repeating: 0, count: rate) : slice)
        }
        let byteCount = try await writer.finish()
        #expect(byteCount > 0)
        // 24 kbit/s for 3 s, with room for the container.
        #expect(byteCount < 15_000)

        let samples = try await SoundFileReader.samples(in: url)
        #expect(abs(samples.count - rate * 3) < rate / 10)
        #expect((samples[0..<(rate / 2)].map(abs).max() ?? 1) < 0.05)
        #expect((samples[(rate * 2)...].map(abs).max() ?? 0) > 0.3)
        await #expect(throws: SoundFileReader.ReadError.self) { try await SoundFileReader.samples(ofTrack: 1, in: url) }
    }

    @Test(.timeLimit(.minutes(1))) func aFileCutShortCanStillBeRead() async throws {
        let folder = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let url = folder.appending(path: "sound.m4a")
        let rate = SoundTrack.sampleRate
        do {
            let writer = try await SoundFileWriter(url: url)
            let noise = (0..<rate).map { _ in Float.random(in: -0.3...0.3) }
            for _ in 0..<25 { try await writer.append(noise) }
            // The file writer's own threads write each fragment some time after its sound
            // was appended; what they have not written when the writer goes is lost. So the
            // writer goes once two fragments, ten seconds each, are on disk.
            while (try? await SoundFileReader.samples(in: url).count) ?? 0 < 2 * SoundFileWriter.fragmentLength {
                try await Task.sleep(for: .milliseconds(10))
            }
            // The writer goes away unfinished, as when the app stops without quitting.
        }
        // What was in the complete fragments is still there.
        let samples = try await SoundFileReader.samples(in: url)
        #expect(samples.count >= 2 * SoundFileWriter.fragmentLength)
    }

    /// A level that rises and falls like speech: loud for a quarter of a second, then quiet
    /// for a quarter. A steady level is the background, which the gate leaves out.
    private static func syllables(at time: Double) -> Float {
        time.truncatingRemainder(dividingBy: 0.5) < 0.25 ? 0.3 : 0.01
    }

    /// A recorder on a host's clock that stands at `start` and a clock that never moves: no
    /// second is closed before the recorder stops, however long feeding it takes, and at the
    /// stop every second that holds samples is.
    private static func recorder(_ library: Library, at start: UInt64, onSoundWritten: @escaping @Sendable (Int64) -> Void) -> SoundRecorder {
        SoundRecorder(library: library, clock: TestClock(), hostTime: { start }, onSoundWritten: onSoundWritten)
    }

    /// The app whose sound `feed` sends.
    private static let player = SoundSource.application("com.example.player")

    /// Feeds the recorder as an app's tap and a microphone would, at the devices' own rates,
    /// with host times from `start` on.
    /// - Parameter inRealTime: Whether each buffer waits for its time. Otherwise all are sent
    ///   at once, with times ahead of the clock, and only a stop closes their seconds; so
    ///   what is written does not depend on how busy the Mac is.
    /// - Returns: The host time after the last buffer.
    private static func feed(
        _ recorder: SoundRecorder?, seconds: Double, from start: UInt64, inRealTime: Bool = false, player: SoundSource = Self.player,
        loudness: (SoundSource, Double) -> Float
    ) async throws -> UInt64 {
        let sources: [(SoundSource, Double)] = [(player, 48_000), (.microphone("test-microphone"), 44_100)]
        let bufferSeconds = 0.1
        var time = start
        let ticksPerSecond = 1 / AVAudioTime.seconds(forHostTime: 1)
        // Each buffer is due at its own time from the start, as a device delivers them, so
        // that the time the sleeps take does not add up.
        let clock = ContinuousClock.now
        for step in 0..<Int(seconds / bufferSeconds) {
            for (source, rate) in sources {
                let count = Int(rate * bufferSeconds)
                let level = loudness(source, Double(step) * bufferSeconds)
                // Taps omit buffers of digital silence. Sending one to the resampler
                // instead lets the onset ring back into the preceding second.
                if source == player && level == 0 { continue }
                let samples = (0..<count).map { Float(sin(Double(step * count + $0) * 0.05)) * level }
                recorder?.submit(samples, from: source, sampleRate: rate, hostTime: time)
            }
            time += UInt64(bufferSeconds * ticksPerSecond)
            guard inRealTime else { continue }
            try await Task.sleep(until: clock + .milliseconds(Int(Double(step + 1) * bufferSeconds * 1000)), clock: .continuous)
        }
        return time
    }

    private final class EndCount: Sendable {
        let count = Mutex(0)
    }

    @Test func aTapWithoutLeadingSilenceKeepsSteadyAndShortSounds() {
        for count in [160, SoundTrack.sampleRate] {
            var gate = SoundGate()
            let samples = [Float](repeating: 0.3, count: count)
            #expect(gate.decide(samples, heard: [0..<count], isPlayed: true) == .begin)
        }
    }

    @Test(.timeLimit(.minutes(1))) func onlyAStopEndsTheRecordersMicrophoneExclusion() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        recorder.leaveOut(.microphone, from: start)
        await recorder.settle()
        let tone = second(noise: 0, burst: 0.3)
        recorder.submit(tone, from: .microphone("test"), sampleRate: Double(SoundTrack.sampleRate), hostTime: start)
        await recorder.stop()
        #expect(try await library.soundsAwaitingText(limit: 1).isEmpty)
        recorder.start()
        recorder.submit(tone, from: .microphone("test"), sampleRate: Double(SoundTrack.sampleRate), hostTime: start)
        await recorder.stop()
        #expect(try await library.soundsAwaitingText(limit: 1).map(\.track) == [.microphone])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    @MainActor func pendingMicrophoneSoundIsCheckedAtAStopOrADeletion(settle: Bool) async throws {
        final class Input: MicrophoneRecording {
            let device = MicrophoneDevice(id: 1, uid: "test", name: "Test", transport: "bltn")
            var sink: AudioDeviceInput.Sink?
            var excludedIsListening = false
            func start(sink: @escaping AudioDeviceInput.Sink, onInterruption: @escaping @MainActor () -> Void) throws { self.sink = sink }
            func stop() { sink = nil }
        }
        let input = Input()
        let clock = TestClock()
        var system = SystemSources.test(clock: clock)
        system.sound.makeMicrophoneInput = { _ in input }
        system.sound.microphoneChoice = { _ in input.excludedIsListening ? .leftOut : .record([input.device]) }
        let defaults = try #require(UserDefaults(suiteName: "SoundTests-\(UUID().uuidString)"))
        let preferences = Preferences(defaults: defaults)
        preferences.audioRecording = .on
        preferences.excludedBundleIDs = ["com.example.excluded"]
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let controller = AudioCaptureController(
            library: library, preferences: preferences, permissions: await PermissionMonitor(system: system.permissions, workspace: NotificationCenter(), clock: TestClock()),
            sources: system.sound, clock: clock, onSoundWritten: { _ in }, onStatusChange: { _ in }
        )
        let syllable = second(noise: 0, burst: 0.3)
        controller.synchronize()
        while input.sink == nil { await Task.yield() }
        // The device sent a buffer. An excluded app opened it before the next check.
        input.sink?(syllable, Double(SoundTrack.sampleRate), 0)
        input.excludedIsListening = true
        if settle { await controller.settle() }
        await controller.stop()
        #expect(input.sink == nil)
        #expect(try await library.soundsAwaitingText(limit: 5).isEmpty)

        // The excluded app has gone by the time recording resumes.
        input.excludedIsListening = false
        controller.synchronize()
        while input.sink == nil { await Task.yield() }
        input.sink?(syllable, Double(SoundTrack.sampleRate), 0)
        await clock.advance(by: .seconds(1))
        await controller.stop()
        #expect(try await library.soundsAwaitingText(limit: 5).map(\.track) == [.microphone])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    @MainActor func settlingNeverOpensANewMicrophone(exclusionsChanged: Bool) async throws {
        let clock = TestClock()
        var system = SystemSources.test(clock: clock)
        var looks = 0
        var opens = 0
        let device = MicrophoneDevice(id: 1, uid: "test", name: "Test", transport: "bltn")
        let make = system.sound.makeMicrophoneInput
        system.sound.makeMicrophoneInput = { opens += 1; return make($0) }
        system.sound.microphoneChoice = { _ in
            looks += 1
            return .record(looks == 1 ? [] : [device])
        }
        let defaults = try #require(UserDefaults(suiteName: "SoundTests-\(UUID().uuidString)"))
        let preferences = Preferences(defaults: defaults)
        preferences.audioRecording = .on
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let controller = AudioCaptureController(
            library: library, preferences: preferences, permissions: await PermissionMonitor(system: system.permissions, workspace: NotificationCenter(), clock: TestClock()),
            sources: system.sound, clock: clock, onSoundWritten: { _ in }, onStatusChange: { _ in }
        )
        controller.synchronize()
        while looks == 0 { await Task.yield() }
        if exclusionsChanged { preferences.excludedBundleIDs = ["com.example.excluded"] }
        await controller.settle()
        #expect(looks == 2)
        #expect(opens == 0)
        await controller.stop()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aLateMicrophoneCheckCannotLetUncheckedSoundReachDisk(excluded: Bool) async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let clock = TestClock()
        let ticks = 1 / AVAudioTime.seconds(forHostTime: 1)
        let recorder = SoundRecorder(library: library, clock: clock, hostTime: { UInt64(clock.hostTime * ticks) }) { _ in }
        recorder.start()
        recorder.checkedMicrophone(through: 0)
        recorder.submit(second(noise: 0, burst: 0.3), from: .microphone("test"), sampleRate: Double(SoundTrack.sampleRate), hostTime: 0)
        // The first tick has been sent before the second one can start waiting.
        await clock.advance(by: .seconds(5))
        await clock.advance(by: .seconds(1))
        if excluded { recorder.leaveOut(.microphone, from: 0) }
        recorder.checkedMicrophone(through: UInt64(clock.hostTime * ticks))
        await recorder.stop()
        let kept = try await library.soundsAwaitingText(limit: 5)
        #expect(kept.map(\.track) == (excluded ? [] : [.microphone]))
    }

    @Test(.timeLimit(.minutes(1))) func aFinalBufferKeepsOnlyTheMicrophoneSamplesThatWereChecked() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let recorder = Self.recorder(library, at: 0) { _ in }
        let tone = second(noise: 0, burst: 0.3)
        recorder.start()
        recorder.checkedMicrophone(through: UInt64(0.75 / AVAudioTime.seconds(forHostTime: 1)))
        for source in [Self.player, .microphone("test")] {
            recorder.submit(tone, from: source, sampleRate: Double(SoundTrack.sampleRate), hostTime: 0)
        }
        await recorder.settle()
        await recorder.stop()
        let sounds = try await library.sounds(from: .distantPast, to: .distantFuture)
        try #require(sounds.count == 2)
        for sound in sounds {
            let end = try #require(sound.endDate)
            #expect(end.timeIntervalSince(sound.startDate) == (sound.track == .microphone ? 0.75 : 1))
        }
    }

    @Test(.timeLimit(.minutes(1))) func aPartialSecondOfTheEchoReferenceBelongsToOneFileAtATime() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let recorder = Self.recorder(library, at: 0) { _ in }
        let rate = SoundTrack.sampleRate
        let mic = SoundSource.microphone("test")
        let quiet = SoundGate.silentSecondsToEnd
        func at(_ second: Int) -> UInt64 { UInt64(Double(second) / AVAudioTime.seconds(forHostTime: 1)) }
        recorder.start()
        recorder.submit(second(noise: 0, burst: 0.3), from: mic, sampleRate: Double(rate), hostTime: 0)
        // The final half-second of the first recording ends the gate. The other
        // half of what was played belongs to the next recording's echo history.
        recorder.submit([Float](repeating: 0, count: rate / 2), from: mic, sampleRate: Double(rate), hostTime: at(quiet))
        recorder.submit([Float](repeating: 0.2, count: rate), from: .played, sampleRate: Double(rate), hostTime: at(quiet))
        recorder.submit(second(noise: 0, burst: 0.3), from: mic, sampleRate: Double(rate), hostTime: at(quiet + 1))
        await recorder.stop()
        let references = try await library.sounds(from: .distantPast, to: .distantFuture).filter { $0.track == .played }
        try #require(references.count == 2)
        #expect(references[0].endDate == references[1].startDate)
        #expect(references[1].startDate.timeIntervalSince(references[0].startDate) == 0.5)
    }

    @Test(.timeLimit(.minutes(1))) func samplesAfterALongGapKeepTheirOwnTime() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let recorder = Self.recorder(library, at: 0) { _ in }
        let offset = Double(SoundRecorder.longestGap + 2)
        let tone = second(noise: 0, burst: 0.3)
        recorder.start()
        for time in [0, offset] {
            let host = UInt64(time / AVAudioTime.seconds(forHostTime: 1))
            recorder.submit(tone, from: Self.player, sampleRate: Double(SoundTrack.sampleRate), hostTime: host)
        }
        await recorder.stop()
        let sounds = try await library.sounds(from: .distantPast, to: .distantFuture)
        try #require(sounds.count == 2)
        #expect(sounds[1].startDate.timeIntervalSince(sounds[0].startDate) == offset)
        for sound in sounds {
            let end = try #require(sound.endDate)
            #expect(end.timeIntervalSince(sound.startDate) == 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func secondsAwaitingTheirTurnToBeWrittenAreNotAGap() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        let seconds = SoundRecorder.longestGap + 1
        let tone = second(noise: 0, burst: 0.3)
        let ticks = 1 / AVAudioTime.seconds(forHostTime: 1)
        // No tick before the stop. Every second has already arrived.
        for second in 0..<seconds {
            recorder.submit(tone, from: Self.player, sampleRate: Double(SoundTrack.sampleRate), hostTime: start + UInt64(Double(second) * ticks))
        }
        await recorder.stop()
        let sound = try #require(try await library.soundsAwaitingText(limit: 1).first)
        let end = try #require(sound.endDate)
        #expect(end.timeIntervalSince(sound.startDate) == Double(seconds))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [0.0, 2.0])
    func aStopWithinASecondEndsAtTheLastSample(gap: TimeInterval) async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        let next = try await Self.feed(recorder, seconds: 1.5, from: start) { _, time in Self.syllables(at: time) }
        let resume = next + UInt64(gap / AVAudioTime.seconds(forHostTime: 1))
        let last = try await Self.feed(recorder, seconds: 1, from: resume) { _, time in Self.syllables(at: time) }
        let rate = SoundTrack.sampleRate
        // Only the app continues. The echo reference plays past both sources.
        recorder.submit([Float](repeating: 0.2, count: rate / 4), from: Self.player, sampleRate: Double(rate), hostTime: last)
        recorder.submit([Float](repeating: 0.2, count: Int(4 + gap) * rate), from: .played, sampleRate: Double(rate), hostTime: start)
        await recorder.stop()
        let sounds = try await library.sounds(from: .distantPast, to: .distantFuture)
        #expect(Set(sounds.map(\.track)) == [Self.player.track, .microphone, .played])
        for sound in sounds {
            let end = try #require(sound.endDate)
            let expected = (sound.track == Self.player.track ? 2.75 : 2.5) + gap
            #expect(abs(end.timeIntervalSince(sound.startDate) - expected) < 0.001)
            let url = library.location.soundURL(relativePath: sound.relativePath)
            let duration = try await SoundFileReader.duration(of: url)
            #expect(abs(duration - expected) < 0.05)
            if sound.track == .played {
                let samples = try await SoundFileReader.samples(in: url)
                let middle = Int((1.5 + gap / 2) * Double(rate))
                #expect((samples[(middle - 100)..<(middle + 100)].map(abs).max() ?? 0) > 0.1)
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func theRecorderWritesWhatItHears() async throws {
        let directory = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let ended = EndCount()
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in ended.count.withLock { $0 += 1 } }
        recorder.start()
        // Sound on both tracks for three seconds, and the recorder stops as soon as it ends:
        // the last of it is kept, though it is younger than the recorder's latency.
        _ = try await Self.feed(recorder, seconds: 3, from: start) { _, time in Self.syllables(at: time) }
        await recorder.stop()

        // A sound for each track, each in a file of its own.
        #expect(ended.count.withLock { $0 } == 2)
        let sounds = try await library.soundsAwaitingText(limit: 10)
        #expect(Set(sounds.map(\.track)) == [Self.player.track, .microphone])
        #expect(Set(sounds.map(\.relativePath)).count == 2)
        for sound in sounds {
            let duration = (sound.endDate ?? sound.startDate).timeIntervalSince(sound.startDate)
            #expect(duration >= 3 && duration <= 4)
            let samples = try await SoundFileReader.samples(in: library.location.soundURL(relativePath: sound.relativePath))
            #expect(abs(Double(samples.count) / Double(SoundTrack.sampleRate) - duration) < 0.2)
            // The last burst, from 2.5 s.
            let lastBurst = samples[(SoundTrack.sampleRate * 25 / 10)..<min(samples.count, SoundTrack.sampleRate * 28 / 10)]
            #expect((lastBurst.map(abs).max() ?? 0) > 0.2)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aDeviceThatChangesItsRateKeepsWhatItSent() async throws {
        let directory = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        let ticksPerSecond = 1 / AVAudioTime.seconds(forHostTime: 1)
        // A microphone at 48 kHz for a second, then at 44.1 kHz for a second, in 100 ms buffers,
        // with a level that rises and falls like speech.
        for step in 0..<20 {
            let rate = step < 10 ? 48_000.0 : 44_100.0
            let count = Int(rate / 10)
            let level = Self.syllables(at: Double(step) / 10)
            let samples = (0..<count).map { Float(sin(Double($0) * 2 * .pi * 440 / rate)) * level }
            recorder.submit(samples, from: .microphone("test-microphone"), sampleRate: rate, hostTime: start + UInt64(Double(step) / 10 * ticksPerSecond))
        }
        await recorder.stop()

        let sound = try #require(try await library.soundsAwaitingText(limit: 10).first { $0.track == .microphone })
        let microphone = try await SoundFileReader.samples(in: library.location.soundURL(relativePath: sound.relativePath))
        let rate = SoundTrack.sampleRate
        func loudest(from first: Double, to last: Double) -> Float {
            microphone[Int(first * Double(rate))..<min(microphone.count, Int(last * Double(rate)))].map(abs).max() ?? 0
        }
        #expect(loudest(from: 0.05, to: 0.95) > 0.2)
        #expect(loudest(from: 1.05, to: 1.95) > 0.2)
    }

    @Test(.timeLimit(.minutes(1))) func aTrackLeftOutIsSilenceWhateverItsSourcesSend() async throws {
        let directory = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        let ticksPerSecond = 1 / AVAudioTime.seconds(forHostTime: 1)
        // The microphone is left out from 1 s to 2 s of the feed, while it keeps sending.
        recorder.leaveOut(.microphone, from: start + UInt64(1.0 * ticksPerSecond))
        recorder.keep(.microphone, from: start + UInt64(2.0 * ticksPerSecond))
        _ = try await Self.feed(recorder, seconds: 3, from: start) { _, time in Self.syllables(at: time) }
        await recorder.stop()

        let sounds = try await library.soundsAwaitingText(limit: 10)
        let rate = SoundTrack.sampleRate
        func samples(of track: SoundTrack) async throws -> [Float] {
            let sound = try #require(sounds.first { $0.track == track })
            return try await SoundFileReader.samples(in: library.location.soundURL(relativePath: sound.relativePath))
        }
        let microphone = try await samples(of: .microphone)
        let system = try await samples(of: Self.player.track)
        // The file begins as the feed does. The encoder smears a few milliseconds across
        // each edge of the stretch left out.
        func loudest(_ samples: [Float], from first: Double, to last: Double) -> Float {
            samples[Int(first * Double(rate))..<min(samples.count, Int(last * Double(rate)))].map(abs).max() ?? 0
        }
        #expect(loudest(microphone, from: 1.05, to: 1.95) < 0.001)
        #expect(loudest(system, from: 1.05, to: 1.95) > 0.2)
        #expect(loudest(microphone, from: 0, to: 0.95) > 0.2)
        #expect(loudest(microphone, from: 2.05, to: 2.95) > 0.2)
    }

    @Test(.timeLimit(.minutes(1))) func whatThisAppPlayedIsKeptOnItsOwnTrackAndOpensNoRecording() async throws {
        let start = mach_absolute_time()
        let ticksPerSecond = 1 / AVAudioTime.seconds(forHostTime: 1)
        let rate = SoundTrack.sampleRate
        // A tone in syllables, after silence.
        func sample(at time: Double) -> Float { Float(sin(time * Double(rate) * 0.07)) * Self.syllables(at: time) / 0.3 * 0.4 }
        func played(from second: Double, seconds: Double, as source: SoundSource, to recorder: SoundRecorder) {
            // In renders of 512 samples, as the engine plays them.
            for render in 0..<Int(seconds * Double(rate) / 512) {
                let first = second + Double(render * 512) / Double(rate)
                let samples = (0..<512).map { sample(at: first + Double($0) / Double(rate)) }
                recorder.submit(samples, from: source, sampleRate: Double(rate), hostTime: start + UInt64(first * ticksPerSecond))
            }
        }
        // The same sound from the Mac opens a recording.
        let other = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")))
        let otherRecorder = Self.recorder(other, at: start) { _ in }
        otherRecorder.start()
        played(from: 0, seconds: 2, as: .system, to: otherRecorder)
        await otherRecorder.stop()
        #expect(try await other.soundsAwaitingText(limit: 10).count == 1)

        let directory = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        func played(from second: Double, seconds: Double) { played(from: second, seconds: seconds, as: .played, to: recorder) }
        // Alone, what this app plays opens no recording.
        played(from: 0, seconds: 2)
        // With the Mac's sound and the microphone, it is kept beside them, at its time.
        let feedStart = start + UInt64(3 * ticksPerSecond)
        played(from: 4, seconds: 1)
        _ = try await Self.feed(recorder, seconds: 3, from: feedStart) { _, time in Self.syllables(at: time) }
        await recorder.stop()

        let sounds = try await library.sounds(from: .distantPast, to: .distantFuture)
        let reference = try #require(sounds.first { $0.track == .played })
        let microphone = try #require(sounds.first { $0.track == .microphone })
        #expect(try await library.soundsAwaitingText(limit: 10).allSatisfy { $0.track != .played })
        let playedTrack = try await SoundFileReader.samples(in: library.location.soundURL(relativePath: reference.relativePath))
        let offset = Int((microphone.startDate.timeIntervalSince(reference.startDate) * Double(rate)).rounded())
        #expect(offset == 2 * rate)
        func loudest(from first: Double, to last: Double) -> Float {
            playedTrack[(offset + Int(first * Double(rate)))..<min(playedTrack.count, offset + Int(last * Double(rate)))].map(abs).max() ?? 0
        }
        #expect(loudest(from: 2.05, to: 2.95) > 0.3)
        #expect(loudest(from: 3.05, to: 3.95) < 0.001)
    }

    @Test func theLogSaysTheMicrophonesWereLeftOutWithoutNamingTheApp() {
        let since = Date(timeIntervalSince1970: 1_000)
        let status = SoundCaptureStatus(
            isOn: true, isTappingMacSound: true, microphonesLeftOutSince: since, microphonePermission: .allowed, systemSoundPermission: .allowed
        )
        let readings = SoundStateSource.readings(for: status)
        #expect(readings.count == 1)
        #expect(readings.first?.kind == SpanRecord.unavailableKind)
        #expect(readings.first?.identifier == Permission.microphone.identifier)
        #expect(readings.first?.value == #"{"reason":"excludedApp"}"#)
        #expect(readings.first?.began == since)
        #expect(readings.first?.bundleID == nil)
    }

    /// The log says no microphone only once a look found none: before the first look it says
    /// nothing of the microphone, and a chosen microphone that could not be opened, like a tap
    /// of the Mac's sound that did not start, could not be captured.
    @Test func theLogSaysWhyNoMicrophoneIsRecordedOnlyOnceItIsKnown() {
        func reasons(hasMicrophone: Bool?, tapping: Bool = true) -> [String: String] {
            let status = SoundCaptureStatus(
                isOn: true, isTappingMacSound: tapping, hasMicrophone: hasMicrophone, microphonePermission: .allowed, systemSoundPermission: .allowed
            )
            let readings = SoundStateSource.readings(for: status)
            return Dictionary(uniqueKeysWithValues: readings.map { ($0.identifier ?? "", $0.value) })
        }
        #expect(reasons(hasMicrophone: nil) == [:])
        #expect(reasons(hasMicrophone: false) == [Permission.microphone.identifier: #"{"reason":"noInputDevice"}"#])
        #expect(reasons(hasMicrophone: true) == [Permission.microphone.identifier: #"{"reason":"captureFailed"}"#])
        #expect(reasons(hasMicrophone: nil, tapping: false) == [Permission.systemAudio.identifier: #"{"reason":"captureFailed"}"#])
    }

    @Test func noReasonIsInferredFromAnUnansweredPermissionCheck() {
        let status = SoundCaptureStatus(isOn: true, microphonePermission: .unknown, systemSoundPermission: .unknown)
        let readings = SoundStateSource.readings(for: status)
        #expect(readings.count == 2)
        #expect(readings.allSatisfy { $0.kind == SpanRecord.unavailableKind && $0.value == "{}" })
    }

    @Test func soundIsStillOpenToBeLeftOutWhenTheMicrophonesAreLookedAt() {
        let lookEvery = AudioCaptureController.microphoneCheckInterval + AudioCaptureController.microphoneCheckTolerance
        #expect(Double(lookEvery.components.seconds) + Double(lookEvery.components.attoseconds) / 1e18 < SoundRecorder.latency)
    }

    /// Runs the recorder for `TEST_RUNNER_SOUND_COST_SECONDS` seconds with two simulated
    /// devices, for measuring what recording costs from outside the process.
    /// `TEST_RUNNER_SOUND_COST_MODE` is `sound` (bursts of sound on both tracks, like
    /// syllables, all of it written), `quiet` (devices that deliver silence: nothing
    /// written), `feed` (the samples are made and not recorded, for the cost of making them)
    /// or `off` (nothing, for the cost of the test process itself).
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["SOUND_COST_SECONDS"] != nil))
    func recordingForAWhile() async throws {
        let environment = ProcessInfo.processInfo.environment
        let seconds = try #require(Double(environment["SOUND_COST_SECONDS"] ?? ""))
        let mode = environment["SOUND_COST_MODE"] ?? "sound"
        guard mode != "off" else {
            try await Task.sleep(for: .seconds(seconds))
            return
        }
        let directory = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let recorder = mode == "feed" ? nil : SoundRecorder(library: library, clock: ContinuousClock(), hostTime: { mach_absolute_time() }) { _ in }
        recorder?.start()
        _ = try await Self.feed(recorder, seconds: seconds, from: mach_absolute_time(), inRealTime: true) { _, time in
            mode == "quiet" ? 0 : Self.syllables(at: time)
        }
        await recorder?.stop()
        let sounds = try await library.soundsAwaitingText(limit: 10)
        let folder = library.location.soundsDirectory
        let bytes = (FileManager.default.subpaths(atPath: folder.path) ?? []).reduce(Int64(0)) {
            $0 + ((try? FileManager.default.attributesOfItem(atPath: folder.appending(path: $1).path)[.size] as? Int64) ?? 0)
        }
        print("SOUND-COST mode \(mode) sounds \(sounds.count) bytes \(bytes) seconds \(seconds)")
    }

    @Test func aTrackIsCutInItsPauses() {
        func next(_ samples: [Float], from start: Int, isComplete: Bool) -> Int? {
            TranscriptionWindows.next(in: samples[start...], isComplete: isComplete, length: 10, search: 4, step: 1)
        }
        // A complete track that fits one window is one window; an empty one has none.
        #expect(next([Float](repeating: 0.5, count: 10), from: 0, isComplete: true) == 10)
        #expect(next([], from: 0, isComplete: true) == nil)
        // A longer one ends each window at the quietest step of the last `search` before its
        // longest end, and the windows follow each other without a gap.
        var samples = [Float](repeating: 0.5, count: 25)
        samples[7] = 0.01
        samples[15] = 0.02
        #expect(next(samples, from: 0, isComplete: true) == 7)
        #expect(next(samples, from: 7, isComplete: true) == 8)
        #expect(next(samples, from: 15, isComplete: true) == 10)
        // A track that goes on settles a window once it holds a sample past the longest end:
        // the same window as once it is complete.
        #expect(next(Array(samples[0..<10]), from: 0, isComplete: false) == nil)
        #expect(next(Array(samples[0..<11]), from: 0, isComplete: false) == 7)
        #expect(next(Array(samples[0..<24]), from: 15, isComplete: false) == nil)
    }

    @Test func onlyDigitalSilenceIsLeftUnread() {
        for quiet in [[Float](), [0, -0.0], [0, 0, 0, 0]] {
            #expect(quiet.withUnsafeBufferPointer { SoundGate.isDigitalSilence($0) })
        }
        for playing: [Float] in [[1, 0, 0], [0, 0, -0.000001]] {
            #expect(!playing.withUnsafeBufferPointer { SoundGate.isDigitalSilence($0) })
        }
        var samples = [Float](repeating: 0, count: TranscriptionWindows.length)
        #expect(SoundGate.isDigitalSilence(samples[...]))
        // A single quiet sample is not digital silence: the window that holds it is read.
        samples[100] = 0.000_01
        #expect(!SoundGate.isDigitalSilence(samples[...]))
    }

    @Test func eachProcessGoesToTheAppItWorksFor() {
        func owner(_ processID: pid_t, app: String?, appProcessID: pid_t? = nil) -> AudioProcess.Owner {
            AudioProcess.Owner(processID: processID, bundleID: nil, app: ResponsibleApp.App(processID: appProcessID ?? processID, bundleID: app))
        }
        let processes: [(AudioObjectID, AudioProcess.Owner)] = [
            (10, owner(100, app: "com.example.browser")),
            // A helper of the browser is the browser's.
            (11, owner(101, app: "com.example.browser", appProcessID: 100)),
            (12, owner(102, app: "com.example.call")),
            // A process that works for no app.
            (13, owner(103, app: nil)),
            (14, AudioProcess.Owner(processID: 104, bundleID: nil, app: nil)),
            // This app, and an excluded app, go to no source.
            (15, owner(999, app: "com.example.self")),
            (16, owner(105, app: "com.example.secret")),
        ]
        let assignment = AudioCaptureController.assignment(processes, ownProcessID: 999, excluding: ExcludedApps(["com.example.secret"]))
        #expect(assignment == [
            .application("com.example.browser"): [10, 11], .application("com.example.call"): [12], .system: [13, 14],
        ])
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["com.example.player", " \tCOM.example.Player "])
    func anEndedTrackWritesNothingUntilItIsKeptAgain(_ app: String) async throws {
        let directory = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        let ticksPerSecond = 1 / AVAudioTime.seconds(forHostTime: 1)
        // The app is excluded before any second closes, and recorded again from 2 s.
        let bundleID = try #require(Self.player.track.bundleID)
        recorder.exclude(ExcludedApps([bundleID], counterparts: { _ in [] }), at: start)
        recorder.exclude(.none, at: start + UInt64(2.0 * ticksPerSecond))
        let source = SoundSource.application(app)
        _ = try await Self.feed(recorder, seconds: 4, from: start, player: source) { _, time in Self.syllables(at: time) }
        await recorder.stop()
        let sounds = try await library.soundsAwaitingText(limit: 10)
        let microphone = try #require(sounds.first { $0.track == .microphone })
        let player = try #require(sounds.first { $0.track == source.track })
        // The app's track begins with the second before its sound came back; the microphones' goes on.
        #expect(player.startDate.timeIntervalSince(microphone.startDate) >= 0.9)
        #expect(sounds.count == 2)
    }

    @Test func replacementsDoNotDeliverAnySampleTwice() {
        let delivery = TapHandover()
        let ticks = AVAudioTime.hostTime(forSeconds: 1)
        func time(_ sample: Int) -> UInt64 { (UInt64(sample) * ticks + 22_050) / 44_100 }
        #expect(delivery.take(1, at: 0, frames: 512, rate: 44_100)?.skip == 0)
        #expect(delivery.take(2, at: 0, frames: 512, rate: 44_100) == nil)
        #expect(delivery.take(1, at: time(512), frames: 512, rate: 44_100)?.skip == 0)
        let took = delivery.take(3, at: time(768), frames: 512, rate: 44_100)
        #expect(took?.skip == 256)
        #expect(took?.isFirst == true)
        #expect(delivery.take(2, at: time(1024), frames: 512, rate: 44_100) == nil)
        #expect(delivery.take(1, at: time(1280), frames: 512, rate: 44_100) == nil)
        #expect(delivery.take(3, at: time(1280), frames: 512, rate: 44_100)?.skip == 0)
    }

    /// What a recorder says of the saving of sound.
    private final class StorageNotes: Sendable {
        let states = Mutex<[CapturePipeline.Storage]>([])
        var last: CapturePipeline.Storage? { states.withLock { $0.last } }

        func recorder(_ library: Library, clock: TestClock) -> SoundRecorder {
            SoundRecorder(library: library, clock: clock, hostTime: { 0 }, onStorageChange: { state in self.states.withLock { $0.append(state) } }) { _ in }
        }
    }

    /// Until its end is stored, a sound counts as still being recorded.
    @Test(.timeLimit(.minutes(1))) func anEndThatCouldNotBeStoredIsTriedAgain() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let database = try SQLiteDatabase.beside(library)
        try database.execute("CREATE TRIGGER refused BEFORE UPDATE OF endDate ON sound BEGIN SELECT RAISE(ABORT, 'refused'); END")
        let clock = TestClock()
        let notes = StorageNotes()
        let recorder = notes.recorder(library, clock: clock)
        recorder.start()
        _ = try await Self.feed(recorder, seconds: 2, from: 0) { source, time in source == Self.player ? Self.syllables(at: time) : 0 }
        await recorder.stop()
        #expect(try await library.unendedSounds().count == 1)
        #expect(notes.last == .notStoring(nil))
        // Each waits for the recorder to wait for its next attempt.
        for _ in 0..<2 { await clock.advance(by: library.retryInterval + .seconds(1)) }
        try database.execute("DROP TRIGGER refused")
        while notes.last != .storing {
            clock.advance(to: clock.now.advanced(by: library.retryInterval + .seconds(1)))
            await Task.yield()
        }
        #expect(try await library.unendedSounds().isEmpty)
        let sounds = try await library.sounds(from: .distantPast, to: .distantFuture)
        let lengths = sounds.map { $0.endDate?.timeIntervalSince($0.startDate) ?? 0 }
        #expect(lengths.count == 1 && lengths.allSatisfy { abs($0 - 2) < 0.01 }, "\(lengths)")
        try await library.close()
    }

    /// One bad sector fails each attempt to read a sound of an earlier run. The disk works, as
    /// the library's changes show, so the fault is the file's: the sound ends by the file's size
    /// and stays. Nothing warns meanwhile, since it says nothing about what is recorded now.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aSoundWhoseFileAlwaysFailsToBeReadEnds(isOfTheDisk: Bool) async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)), retryInterval: .zero)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let sound = try await library.beginSound(.microphone, at: start)
        let url = library.location.soundURL(relativePath: sound.relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = SoundFileWriter.bitRate / 8 * 20
        try Data(repeating: 1, count: size).write(to: url)
        // The launch cannot read it either, and leaves it to the recorder.
        await SoundRecorder.endInterruptedSounds(in: library)
        #expect(try await library.unendedSounds().map(\.id) == [sound.id])
        let failure: any Error = isOfTheDisk ? CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(.EIO)]) : SoundFileReader.ReadError.failed(nil)
        let attempts = Mutex(0)
        let notes = StorageNotes()
        let recorder = SoundRecorder(
            library: library, clock: TestClock(), hostTime: { 0 }, onStorageChange: { state in notes.states.withLock { $0.append(state) } },
            measure: { _ in
                attempts.withLock { $0 += 1 }
                // Something else is saved between two attempts.
                _ = try await library.endSound(id: library.beginSound(.system, at: start).id, at: start + 1, byteCount: 1)
                throw failure
            }
        ) { _ in }
        while try await !library.unendedSounds().isEmpty { await Task.yield() }
        await recorder.settle()
        // The launch's attempt counts: two more of the recorder's make three.
        #expect(attempts.withLock { $0 } == 2)
        let ended = try #require(try await library.sounds(from: .distantPast, to: .distantFuture).first { $0.id == sound.id })
        #expect(ended.endDate == start + 20)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(notes.states.withLock { $0.isEmpty })
        try await library.close()
    }

    /// A sound file that cannot be made leaves no sound, and is said until sound is saved again.
    @Test(.timeLimit(.minutes(1))) func soundThatCannotBeWrittenIsSaidUntilSoundIsSaved() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let folder = library.location.soundsDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let notes = StorageNotes()
        let recorder = notes.recorder(library, clock: TestClock())
        recorder.start()
        let end = try await Self.feed(recorder, seconds: 2, from: 0) { source, time in source == Self.player ? Self.syllables(at: time) : 0 }
        await recorder.settle()
        #expect(notes.last == .notStoring(.notPermitted))
        #expect(try await library.sounds(from: .distantPast, to: .distantFuture).isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        _ = try await Self.feed(recorder, seconds: 2, from: end) { source, time in source == Self.player ? Self.syllables(at: time) : 0 }
        await recorder.settle()
        #expect(notes.last == .storing)
        #expect(try await library.sounds(from: .distantPast, to: .distantFuture).count == 1)
        await recorder.stop()
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func sleepOpensANewRecordingAtTheTimeOfWake() async throws {
        let directory = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = mach_absolute_time()
        let sleep = Mutex<TimeInterval>(0)
        let recorder = SoundRecorder(library: library, clock: TestClock(), hostTime: { start }, sleepTime: { sleep.withLock { $0 } }) { _ in }
        recorder.start()
        let wake = try await Self.feed(recorder, seconds: 2, from: start) { _, time in Self.syllables(at: time) }
        sleep.withLock { $0 = 600 }
        _ = try await Self.feed(recorder, seconds: 2, from: wake) { _, time in Self.syllables(at: time) }
        await recorder.stop()
        let sounds = try await library.soundsAwaitingText(limit: 10).filter { $0.track == Self.player.track }
        try #require(sounds.count == 2)
        #expect(abs(sounds[1].startDate.timeIntervalSince(sounds[0].startDate) - 602) < 0.001)
    }

    @Test(.timeLimit(.minutes(1))) func exclusionsCoverDepartedAndLateSourcesAndSettleMicrophones() async throws {
        let directory = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        let end = try await Self.feed(recorder, seconds: 2.5, from: start) { _, time in Self.syllables(at: time) }
        recorder.remove(Self.player)
        let app = try #require(Self.player.track.bundleID)
        recorder.exclude(ExcludedApps([app.uppercased()]), at: end)
        await recorder.settle()
        let kept = try await library.sounds(from: .distantPast, to: .distantFuture)
        try #require(kept.count == 1)
        #expect(kept[0].track == .microphone)
        let stop = try #require(kept[0].endDate)
        #expect(abs(stop.timeIntervalSince(kept[0].startDate) - 2.5) < 0.01)
        _ = try await Self.feed(recorder, seconds: 2, from: end) { _, time in Self.syllables(at: time) }
        await recorder.stop()
        #expect(try await library.soundsAwaitingText(limit: 10).allSatisfy { $0.track == .microphone })
    }

    @Test(.timeLimit(.minutes(1))) func aCutKeepsThePacketsAwayFromItAsTheyWere() async throws {
        let folder = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let url = folder.appending(path: "sound.m4a")
        let rate = SoundTrack.sampleRate
        let writer = try await SoundFileWriter(url: url)
        let tone = (0..<(rate * 6)).map { Float(sin(Double($0) * 2 * .pi * 330 / Double(rate)) * 0.4 + sin(Double($0) * 0.0007) * 0.1) }
        try await writer.append(tone)
        _ = try await writer.finish()
        let original = try await SoundFileReader.samples(in: url)

        // A part from the start, one between two cuts, and one to the end.
        // In the third range exactly two packets survive, including the last of the two.
        let ranges = [0..<20_000, 30_000..<50_000, 55_000..<60_000, 70_000..<Int.max]
        let urls = ranges.indices.map { folder.appending(path: "part\($0).m4a") }
        let parts = try await SoundFileCut.write(trackIndex: 0, of: url, ranges: ranges, to: urls)
        let packet = SoundFileCut.packetLength
        for (index, part) in parts.enumerated() {
            let part = try #require(part)
            let range = ranges[index]
            // Nothing of what was cut out is in a part: it lies a packet or more inside its range.
            #expect(range.lowerBound == 0 ? part.start == 0 : part.start >= range.lowerBound + packet)
            #expect(range.upperBound == .max ? part.start + part.sampleCount >= original.count : part.start + part.sampleCount <= range.upperBound - packet)
            let samples = try await SoundFileReader.samples(in: urls[index])
            #expect(samples.count == part.sampleCount)
            if index == 2 { #expect(samples.count == 2 * packet) }
            // After the first packet, which is decoded without the one before it, the part is
            // the original's sound.
            let from = range.lowerBound > 0 ? packet : 0
            let compared = from..<min(samples.count, part.sampleCount, original.count - part.start)
            let difference = compared.map { abs(samples[$0] - original[part.start + $0]) }.max() ?? 1
            #expect(difference < 0.001, "\(index) \(part)")
        }
        // A range too short to keep a packet a packet away from its cuts keeps none.
        #expect(!(0..<10_000).contains { SoundFileCut.keeps(5_000..<8_000, packetAt: $0) })
        #expect(SoundFileCut.keeps(0..<Int.max, packetAt: -2_112))
    }
}
