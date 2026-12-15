import AVFoundation
import Foundation
import Testing
@testable import App

/// Sound kept as one track for each app: the sound of an earlier library, recorded with every
/// app together, becomes tracks of the same shape, and deleting what was recorded of an app
/// deletes its sound.
@Suite(.temporaryFolder) struct SoundTrackTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let rate = SoundTrack.sampleRate

    /// A tone of `seconds`, its level rising and falling, so that a decoded sample is told from silence.
    private func tone(seconds: Int, frequency: Double) -> [Float] {
        (0..<(seconds * rate)).map { Float(sin(Double($0) * 2 * .pi * frequency / Double(rate))) * 0.4 }
    }

    /// The loudness of a stretch of samples, in seconds from their start.
    private func level(_ samples: [Float], from first: Double, to last: Double) -> Float {
        let range = Int(first * Double(rate))..<min(samples.count, Int(last * Double(rate)))
        guard !range.isEmpty else { return 0 }
        return samples[range].map(abs).max() ?? 0
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func anEarlierSoundKeepsItsTracksAndAnExcludedAppsSoundIsDeleted(hasPlayback: Bool) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "SoundTrackTests-\(UUID().uuidString)"))
        // A library of an earlier version, with one sound of both tracks of ten seconds: half of
        // it transcribed on each track, with one sentence on each.
        let played = tone(seconds: 10, frequency: 220)
        let heard = tone(seconds: 10, frequency: 330)
        let relativePath = try await Library.recordEarlierFile(
            at: location, start: start, played: played, heard: heard, playback: hasPlayback ? tone(seconds: 10, frequency: 440) : nil
        )
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            for track in ["system", "microphone"] {
                try database.run("INSERT INTO soundWindow (soundID, track, start, end) VALUES (1, ?, 0, ?)", track, 5 * rate)
            }
            try database.run("INSERT INTO device (id, identifier, model) VALUES (99, 'TEST-DEVICE', 'Test1,1')")
            for (track, second) in [("system", 1.0), ("microphone", 2.0)] {
                try database.run(
                    """
                    INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source)
                    VALUES ('speech', 99, ?, ?, 0, ?, '{"sound":1}', 'test')
                    """,
                    start.addingTimeInterval(second), start.addingTimeInterval(second + 1), track
                )
            }
        }
        let library = try Library(location: location)

        // The sound is two tracks of one file, each transcribed where it was, with its sentences.
        let sounds = try await library.sounds(from: .distantPast, to: .distantFuture)
        #expect(sounds.map(\.track) == (hasPlayback ? [.mixed, .microphone, .played] : [.mixed, .microphone]))
        #expect(sounds.map(\.trackIndex) == Array(0..<(hasPlayback ? 3 : 2)))
        #expect(Set(sounds.map(\.relativePath)) == [relativePath])
        let mixed = sounds[0], microphone = sounds[1]
        #expect(try await library.transcribedEnd(ofSound: mixed.id) == 5 * rate)
        #expect(try await library.transcribedEnd(ofSound: microphone.id) == 5 * rate)
        let speech = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        #expect(speech.map(\.identifier) == ["mixed", "microphone"])
        #expect(speech.map { $0.value.contains("\"sound\":\(mixed.id)") } == [true, false])
        #expect(speech.map { $0.value.contains("\"sound\":\(microphone.id)") } == [false, true])
        #expect(try await library.moment(at: start.addingTimeInterval(3)).sounds.map(\.track) == [.mixed, .microphone])
        // Each row reads its own track of the file.
        let url = location.soundURL(relativePath: relativePath)
        #expect(level(try await SoundFileReader.samples(ofTrack: mixed.trackIndex, in: url), from: 1, to: 9) > 0.3)
        #expect(level(try await SoundFileReader.samples(ofTrack: microphone.trackIndex, in: url), from: 1, to: 9) > 0.3)

        // Ten seconds later, sound recorded a track for each app: a call app's, a player's
        // and the microphones'. The call app played all along, and used a microphone from
        // 3 s to 5 s of each recording.
        let later = start.addingTimeInterval(20)
        let call = try await library.recordTestSound(.application("com.example.call"), at: later, samples: tone(seconds: 10, frequency: 440))
        let player = try await library.recordTestSound(.application("com.example.player"), at: later, samples: tone(seconds: 10, frequency: 550))
        try await library.recordTestSound(.microphone, at: later, samples: heard)
        let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        for (kind, from, to) in [
            (AudioStateSource.outputUseKind, 0.0, 30.0), (AudioStateSource.inputUseKind, 3.0, 5.0), (AudioStateSource.inputUseKind, 23.0, 25.0),
        ] {
            _ = try await library.insert(SpanRecord(
                kind: kind, deviceID: deviceID, startDate: start.addingTimeInterval(from), endDate: start.addingTimeInterval(to), resolution: 0,
                identifier: "com.example.call", value: #"{"bundleID":"com.example.call"}"#, source: "test"
            ))
        }
        #expect(try await library.mixedSoundCount(ofApps: ["COM.example.call"]) == 1)
        #expect(try await library.mixedSoundCount(ofApps: ["com.example.player"]) == 0)
        // The app's track and the two sounds of the microphones it listened in.
        #expect(try await library.holdsRecordings(ofApps: ["com.example.call"]))

        let deletion = await library.deleteRecordings(ofApps: ["com.example.call"])
        #expect(deletion.deleted.sounds == 3)
        #expect(deletion.isComplete)
        #expect(try await !library.holdsRecordings(ofApps: ["com.example.call"]))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: location.soundURL(relativePath: call.relativePath).path))

        let left = try await library.sounds(from: .distantPast, to: .distantFuture)
        // What every app played together stays, in a file of its own; so does the player's track.
        let keptMixed = try #require(left.first { $0.track == .mixed })
        #expect(keptMixed.id == mixed.id && keptMixed.trackIndex == 0 && keptMixed.relativePath != relativePath)
        let mixedSamples = try await SoundFileReader.samples(in: location.soundURL(relativePath: keptMixed.relativePath))
        #expect(mixedSamples.count == played.count)
        #expect(zip(mixedSamples, played).dropFirst(rate).prefix(8 * rate).map { abs($0 - $1) }.max() ?? 1 < 0.05)
        #expect(try await library.transcribedEnd(ofSound: mixed.id) == 5 * rate)
        #expect(left.contains { $0.id == player.id })
        #expect(left.contains { $0.track == .played } == hasPlayback)
        #expect(!left.contains { $0.track == .application("com.example.call") })
        // The microphones are cut where the app listened: two parts of each recording, to be
        // transcribed again, with nothing of the cut stretch.
        let microphones = left.filter { $0.track == .microphone }.sorted { $0.startDate < $1.startDate }
        #expect(microphones.count == 4)
        for (part, (from, to)) in zip(microphones, [(0.0, 3.0), (5.0, 10.0), (20.0, 23.0), (25.0, 30.0)]) {
            let partStart = part.startDate.timeIntervalSince(start)
            let partEnd = try #require(part.endDate).timeIntervalSince(start)
            #expect(partStart >= from && partStart < from + 0.2, "\(partStart)")
            #expect(partEnd <= to && partEnd > to - 0.2, "\(partEnd)")
            #expect(part.trackIndex == 0)
            let samples = try await SoundFileReader.samples(in: location.soundURL(relativePath: part.relativePath))
            #expect(samples.count == Int(((partEnd - partStart) * Double(rate)).rounded()))
            #expect(level(samples, from: 0.1, to: partEnd - partStart - 0.1) > 0.3)
        }
        let waiting = Set(try await library.soundsAwaitingText(limit: 10).map(\.id))
        #expect(microphones.allSatisfy { waiting.contains($0.id) })
        // The speech of the microphone sound that was cut goes with it.
        #expect(try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind]).map(\.identifier) == ["mixed"])
    }
}
