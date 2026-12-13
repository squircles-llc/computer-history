import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import App

/// The parts of sound capture that do not need a device: when a recording begins and ends,
/// how sources are lined up in time, which microphones are chosen, and the file format.
@Suite(.temporaryFolder) struct SoundTests {
    /// One second of noise at `noise`, with a burst of `burst` in its middle when given.
    private func second(noise: Float, burst: Float? = nil) -> [SoundTrack: [Float]] {
        var samples = (0..<SoundTrack.sampleRate).map { _ in Float.random(in: -noise...noise) }
        if let burst {
            for index in 6000..<9000 { samples[index] = Float(sin(Double(index) * 0.2)) * burst }
        }
        return [.microphone: samples, .system: [Float](repeating: 0, count: SoundTrack.sampleRate)]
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
        first[.microphone]!.replaceSubrange(0..<(rate / 2), with: repeatElement(0, count: rate / 2))
        #expect(gate.decide(first, heard: [.microphone: [(rate / 2)..<rate], .system: [0..<rate]]) == .skip)
        for _ in 0..<5 { #expect(gate.decide(second(noise: 0.003)) == .skip) }
        // A track that nothing was heard on is not measured at all.
        #expect(gate.decide([.microphone: [Float](repeating: 0, count: rate)], heard: [.microphone: []]) == .skip)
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
        _ = try await Self.feed(recorder, seconds: 6, from: start) { _, time in time < 3 ? 0.002 : Self.syllables(at: time) }
        await recorder.stop()
        let sound = try #require(try await library.soundsAwaitingText(limit: 10).first)
        let duration = (sound.endDate ?? sound.startDate).timeIntervalSince(sound.startDate)
        #expect(duration >= 3.9 && duration <= 4.1)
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

    @Test(.timeLimit(.minutes(1))) func aSoundFileHoldsBothTracksAtTheirLength() async throws {
        let folder = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let url = folder.appending(path: "sound.m4a")
        let writer = try await SoundFileWriter(url: url)
        let rate = SoundTrack.sampleRate
        let tone = (0..<(rate * 3)).map { Float(sin(Double($0) * 2 * .pi * 440 / Double(rate)) * 0.5) }
        // One second at a time, as the recorder writes; the microphone gave nothing at first.
        for second in 0..<3 {
            let slice = Array(tone[(second * rate)..<((second + 1) * rate)])
            try await writer.append(second == 0 ? [.system: slice] : [.system: slice, .microphone: slice])
        }
        let byteCount = await writer.finish()
        #expect(byteCount > 0)
        // 24 kbit/s for two tracks of 3 s, with room for the container.
        #expect(byteCount < 30_000)

        let system = try await SoundFileReader.samples(of: .system, in: url)
        let microphone = try await SoundFileReader.samples(of: .microphone, in: url)
        #expect(abs(system.count - rate * 3) < rate / 10)
        #expect(abs(microphone.count - rate * 3) < rate / 10)
        #expect((system.map(abs).max() ?? 0) > 0.3)
        #expect((microphone[0..<(rate / 2)].map(abs).max() ?? 1) < 0.05)
        #expect((microphone[(rate * 2)...].map(abs).max() ?? 0) > 0.3)
    }

    @Test(.timeLimit(.minutes(1))) func aFileCutShortCanStillBeRead() async throws {
        let folder = TemporaryFolder.current.appending(path: "SoundTests-\(UUID().uuidString)")
        let url = folder.appending(path: "sound.m4a")
        let rate = SoundTrack.sampleRate
        do {
            let writer = try await SoundFileWriter(url: url)
            let noise = (0..<rate).map { _ in Float.random(in: -0.3...0.3) }
            for _ in 0..<25 { try await writer.append([.system: noise]) }
            // The file writer's own threads write each fragment some time after its sound
            // was appended; what they have not written when the writer goes is lost. So the
            // writer goes once two fragments, ten seconds each, are on disk.
            while (try? await SoundFileReader.samples(of: .system, in: url).count) ?? 0 < 2 * SoundFileWriter.fragmentLength {
                try await Task.sleep(for: .milliseconds(10))
            }
            // The writer goes away unfinished, as when the app stops without quitting.
        }
        // What was in the complete fragments is still there.
        let samples = try await SoundFileReader.samples(of: .system, in: url)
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

    /// Feeds the recorder as two devices would, at the devices' own rates, with host times
    /// from `start` on.
    /// - Parameter inRealTime: Whether each buffer waits for its time. Otherwise all are sent
    ///   at once, with times ahead of the clock, and only a stop closes their seconds; so
    ///   what is written does not depend on how busy the Mac is.
    /// - Returns: The host time after the last buffer.
    private static func feed(
        _ recorder: SoundRecorder?, seconds: Double, from start: UInt64, inRealTime: Bool = false,
        loudness: (SoundSource, Double) -> Float
    ) async throws -> UInt64 {
        let sources: [(SoundSource, Double)] = [(.system, 48_000), (.microphone("test-microphone"), 44_100)]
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

    @Test(.timeLimit(.minutes(1)), arguments: [0.0, 2.0])
    func aStopWithinASecondEndsAtTheLastSample(gap: TimeInterval) async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString)))
        let start = mach_absolute_time()
        let recorder = Self.recorder(library, at: start) { _ in }
        recorder.start()
        let next = try await Self.feed(recorder, seconds: 1.5, from: start) { _, time in Self.syllables(at: time) }
        let resume = next + UInt64(gap / AVAudioTime.seconds(forHostTime: 1))
        let last = try await Self.feed(recorder, seconds: 1, from: resume) { _, time in Self.syllables(at: time) }
        recorder.submit([Float](repeating: 0.2, count: 8_000), from: .played, sampleRate: Double(SoundTrack.sampleRate), hostTime: last)
        await recorder.stop()
        let sound = try #require(try await library.soundsAwaitingText(limit: 1).first)
        let end = try #require(sound.endDate)
        let expected = 2.5 + gap
        #expect(abs(end.timeIntervalSince(sound.startDate) - expected) < 0.001)
        let duration = try await SoundFileReader.duration(of: library.location.soundURL(relativePath: sound.relativePath))
        #expect(abs(duration - expected) < 0.05)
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

        #expect(ended.count.withLock { $0 } == 1)
        let sounds = try await library.soundsAwaitingText(limit: 10)
        let sound = try #require(sounds.first)
        #expect(sounds.count == 1)
        let duration = (sound.endDate ?? sound.startDate).timeIntervalSince(sound.startDate)
        #expect(duration >= 3 && duration <= 4)
        let url = library.location.soundURL(relativePath: sound.relativePath)
        for track in SoundTrack.transcribed {
            let samples = try await SoundFileReader.samples(of: track, in: url)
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

        let sound = try #require(try await library.soundsAwaitingText(limit: 10).first)
        let microphone = try await SoundFileReader.samples(of: .microphone, in: library.location.soundURL(relativePath: sound.relativePath))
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

        let sound = try #require(try await library.soundsAwaitingText(limit: 10).first)
        let url = library.location.soundURL(relativePath: sound.relativePath)
        let rate = SoundTrack.sampleRate
        let microphone = try await SoundFileReader.samples(of: .microphone, in: url)
        let system = try await SoundFileReader.samples(of: .system, in: url)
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

        let sounds = try await library.soundsAwaitingText(limit: 10)
        let sound = try #require(sounds.first)
        #expect(sounds.count == 1)
        let url = library.location.soundURL(relativePath: sound.relativePath)
        let playedTrack = try await SoundFileReader.samples(of: .played, in: url)
        let system = try await SoundFileReader.samples(of: .system, in: url)
        // The tracks line up from the start; the decoder may give a track the encoder's last
        // packet whole, under 1,024 samples more.
        #expect(playedTrack.count >= system.count && playedTrack.count < system.count + 1_024)
        // The file starts at 2 s: what was played from 4 s to 5 s is at 2 s to 3 s in it, and
        // nothing else is.
        func loudest(from first: Double, to last: Double) -> Float {
            playedTrack[Int(first * Double(rate))..<min(playedTrack.count, Int(last * Double(rate)))].map(abs).max() ?? 0
        }
        #expect(loudest(from: 0, to: 1.95) < 0.001)
        #expect(loudest(from: 2.05, to: 2.95) > 0.3)
        #expect(loudest(from: 3.05, to: 4) < 0.001)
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
        var samples = [Float](repeating: 0, count: TranscriptionWindows.length)
        #expect(TranscriptionWindows.isDigitalSilence(samples[...]))
        // A single quiet sample is not digital silence: the window that holds it is read.
        samples[100] = 0.000_01
        #expect(!TranscriptionWindows.isDigitalSilence(samples[...]))
    }
}
