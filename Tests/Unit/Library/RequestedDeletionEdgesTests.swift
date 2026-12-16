import Foundation
import Synchronization
import Testing
@testable import App

/// What a request to delete recordings keeps at its edges: what was recorded after the moment
/// the user confirmed, and the states that tell whose a recording that is left is.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct RequestedDeletionEdgesTests {
    private func microphoneUse(_ world: RetentionWorld, from start: TimeInterval, to end: TimeInterval?, resolution: TimeInterval = 0, app: String = "excluded") async throws -> Int64 {
        try await world.library.insert(SpanRecord(
            kind: AudioStateSource.inputUseKind, deviceID: world.device, startDate: world.at(start), endDate: end.map(world.at), resolution: resolution,
            identifier: "1", value: #"{"bundleID":"\#(app)"}"#, source: "test"
        ))
    }

    private func excludedSoundUse(_ world: RetentionWorld, from start: Date, to end: Date) async throws -> [SpanRecord] {
        try await world.library.excludedSoundUse(ExcludedApps(["excluded"], counterparts: { _ in [] }), from: start, to: end)
    }

    private func sounds(_ world: RetentionWorld) async throws -> [SoundRecord] {
        try await world.library.sounds(from: .distantPast, to: .distantFuture)
    }

    private func clear(_ world: RetentionWorld, at seconds: TimeInterval) async throws -> RecordingsDeletion {
        let id = try await world.library.requestDeletion(ofApps: nil, at: world.at(seconds))
        return try #require(try await world.library.runDeletions()[id])
    }

    /// One sealed movie holds a frame from before the moment and one from after it. Delete All
    /// writes the movie again with the later frame alone, and is done.
    @Test func deleteAllWritesAgainAMovieThatCrossesTheMoment() async throws {
        let world = try await RetentionWorld()
        try await world.recordMovie(id: 1, [.init(id: 1, seconds: 9, gray: 40), .init(id: 2, seconds: 11, gray: 200)])
        try await clear(world, at: 10).requireComplete()
        #expect(try await world.library.frame(id: 1) == nil)
        #expect(try await world.library.frame(id: 2) != nil)
        #expect(try world.raw.query("SELECT COUNT(*) FROM deletion") { $0.integer(0) } == [0])
        try await world.library.close()
    }

    /// The sound of the microphone could not be written again: it stays whole, and so does the
    /// use that tells which of its stretches playback and agents leave out.
    @Test func deleteAllKeepsTheUseOfASoundThatCouldNotBeCut() async throws {
        let world = try await RetentionWorld()
        _ = try await world.recordSound(.microphone, from: 0, for: 100)
        let use = try await microphoneUse(world, from: 10, to: 20)
        try await world.library.commit()
        try world.raw.execute("CREATE TRIGGER stop BEFORE INSERT ON sound BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        let deletion = try await clear(world, at: 50)
        #expect(!deletion.isComplete)
        #expect(try await sounds(world).count == 1)
        #expect(try await world.span(use) != nil)
        #expect(try await !excludedSoundUse(world, from: world.at(12), to: world.at(13)).isEmpty)
        try await world.library.close()
    }

    /// A use that ended before the moment, but within its resolution of a sound that is kept,
    /// still silences the start of that sound.
    @Test func deleteAllKeepsAUseWithinItsResolutionOfAKeptSound() async throws {
        let world = try await RetentionWorld()
        let use = try await microphoneUse(world, from: 2, to: 9, resolution: 5)
        _ = try await world.recordSound(.microphone, from: 10, for: 10)
        #expect(try await !excludedSoundUse(world, from: world.at(11), to: world.at(12)).isEmpty)
        try await clear(world, at: 10).requireComplete()
        #expect(try await world.span(use) != nil)
        #expect(try await !excludedSoundUse(world, from: world.at(11), to: world.at(12)).isEmpty)
        try await world.library.close()
    }

    /// The run before left a window and a use of the microphone open, and the activity log has
    /// not ended them: until it does, they tell of every later recording, so Delete All waits,
    /// and keeps them and what was recorded after the moment.
    @Test func deleteAllWaitsForTheLaunchRecoveryOfTheActivityLog() async throws {
        let first = try await RetentionWorld()
        let value = WindowValue(bundleID: "excluded", applicationName: "Excluded", title: "behind", displayID: 1, isFront: false)
        let window = try await first.library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: first.device, startDate: first.at(0), endDate: nil, resolution: 0, identifier: nil,
            value: StateReading.encoded(value), source: "test"
        ))
        let use = try await microphoneUse(first, from: 0, to: nil)
        try await first.recordMovie(id: 1, [.init(id: 1, seconds: 5, gray: 40), .init(id: 2, seconds: 75, gray: 200)])
        let sound = try await first.recordSound(.microphone, from: 74, for: 4)
        try await first.recordSpeech("later words", from: 75, to: 77, in: sound)
        try await first.library.close()

        let world = try await RetentionWorld(reopening: first.location)
        let id = try await world.library.requestDeletion(ofApps: nil, at: world.at(10))
        #expect(try await world.library.runDeletions()[id]?.problem == .notDeleted)
        #expect(try await world.span(window) != nil)
        #expect(try await world.span(use) != nil)
        #expect(try await world.library.frame(id: 1) != nil)
        #expect(try await world.library.frame(id: 2) != nil)
        #expect(try await sounds(world).count == 1)
        try await world.library.close()
    }

    /// A run of typing from before the moment to after it stays whole: its keys have no times of
    /// their own, and nothing typed after the moment goes. A run that ended before it goes.
    @Test func deleteAllKeepsTypingThatWentOnPastTheMoment() async throws {
        let world = try await RetentionWorld()
        try await world.recordTyping("gone", at: 8, for: 1.5)
        try await world.recordTyping("crossing", at: 9.9, for: 0.2)
        try await clear(world, at: 10).requireComplete()
        let typed = try await world.typedTexts()
        #expect(typed.count == 1 && typed.allSatisfy { $0.contains("crossing") }, "\(typed)")
        try await world.library.close()
    }

    /// A sound that ends just after the moment is cut two packets before it: what is kept begins
    /// less than 0.2 s before the moment, and nothing after the moment is lost.
    @Test(arguments: [10.05, 10.5, 70.0]) func deleteAllCutsASoundThatEndsAfterTheMoment(end: Double) async throws {
        let world = try await RetentionWorld()
        let samples = (0..<Int(end * Double(SoundTrack.sampleRate))).map { Float(sin(Double($0) * 2 * .pi * 440 / Double(SoundTrack.sampleRate)) * 0.4) }
        _ = try await world.library.recordTestSound(.system, at: world.at(0), samples: samples)
        let moment = end > 60 ? 60.0 : 10.0
        try await clear(world, at: moment).requireComplete()
        let kept = try await sounds(world)
        #expect(kept.count == 1)
        let first = try #require(kept.first)
        #expect(first.startDate < world.at(moment) && first.startDate > world.at(moment - 0.2), "\(first.startDate.timeIntervalSince(world.at(moment)))")
        #expect(abs(try #require(first.endDate).timeIntervalSince(world.at(end))) < 0.01)
        try await world.library.close()
    }

    /// The microphone records across the moment of a request for apps, and is still recording:
    /// the request is not done, also after Try Again, until the sound ends and is cut.
    @Test func aRequestWaitsForASoundStillBeingRecorded() async throws {
        let world = try await RetentionWorld()
        let sound = try await world.library.beginSound(.microphone, at: world.at(0))
        let writer = try await SoundFileWriter(url: world.location.soundURL(relativePath: sound.relativePath))
        for _ in 0..<20 { try await writer.append([Float](repeating: 0.25, count: SoundTrack.sampleRate)) }
        _ = try await microphoneUse(world, from: 5, to: 8)
        let id = try await world.library.requestDeletion(ofApps: ["excluded"], at: world.at(15))
        #expect(try await world.library.runDeletions()[id]?.problems.contains(.soundBeingRecorded) == true)
        try await world.library.commit()
        #expect(try world.raw.query("SELECT rowsGone FROM deletion WHERE id = ?", [id]) { $0.integer(0) } == [0])
        try await world.library.retryDeletions()
        #expect(try await world.library.runDeletions()[id]?.problems.contains(.soundBeingRecorded) == true)
        #expect(try await !world.library.untoldDeletionProblems().isEmpty)
        try await world.library.endSound(id: sound.id, at: world.at(20), byteCount: try await writer.finish())
        try await world.library.retryDeletions()
        try #require(try await world.library.runDeletions()[id]).requireComplete()
        #expect(try world.raw.query("SELECT COUNT(*) FROM deletion") { $0.integer(0) } == [0])
        let kept = try await sounds(world).filter { $0.track == .microphone }.map { [$0.startDate.timeIntervalSince(world.at(0)), $0.endDate?.timeIntervalSince(world.at(0))] }
        #expect(kept.count == 2, "\(kept)")
        try await world.library.close()
    }

    /// A sound of an earlier run is left unended, and its file cannot be read. Before each pass it
    /// is measured again, by the recorder's rule: it stays open until three attempts over six
    /// pauses failed, and then ends by the size of its file, and Delete All is done.
    @Test func deleteAllEndsADamagedSoundOfAnEarlierRun() async throws {
        let pause = Duration.milliseconds(20)
        let world = try await RetentionWorld(retryInterval: pause)
        let begun = try await world.library.beginSound(.microphone, at: world.at(0))
        let url = world.location.soundURL(relativePath: begun.relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<6_000).map { UInt8(truncatingIfNeeded: $0 &* 37) }).write(to: url)
        await world.library.leaveUnended(SoundRecord(id: begun.id, track: .microphone, relativePath: begun.relativePath, startDate: world.at(0), endDate: nil))
        for _ in 0..<2 {
            await SoundRecorder.endSoundsLeftUnended(in: world.library)
            #expect(try await sounds(world).first?.endDate == nil)
            try await Task.sleep(for: pause * 4)
        }
        await SoundRecorder.endSoundsLeftUnended(in: world.library)
        #expect(await world.library.takeSoundsLeftUnended().isEmpty)
        let ended = try #require(try await sounds(world).first)
        #expect(abs(try #require(ended.endDate).timeIntervalSince(world.at(6_000 * 8 / Double(SoundFileWriter.bitRate)))) < 0.01)
        try await clear(world, at: 100).requireComplete()
        #expect(try await sounds(world).isEmpty)
        #expect(try world.raw.query("SELECT COUNT(*) FROM deletion") { $0.integer(0) } == [0])
        try await world.library.close()
    }

    /// The disk fails once while a sound of an earlier run is measured before a pass: the sound
    /// stays open and the request waits, and when the disk works again the sound ends at its
    /// measured length, not by the size of its file.
    @Test func aSoundOfAnEarlierRunIsNotEndedWhileTheDiskFails() async throws {
        let world = try await RetentionWorld(retryInterval: .zero)
        let samples = [Float](repeating: 0.25, count: 20 * SoundTrack.sampleRate)
        let recorded = try await world.library.recordTestSound(.microphone, at: world.at(0), samples: samples)
        try await world.library.commit()
        try world.raw.run("UPDATE sound SET endDate = NULL WHERE id = ?", recorded.id)
        await world.library.leaveUnended(SoundRecord(id: recorded.id, track: .microphone, relativePath: recorded.relativePath, startDate: world.at(0), endDate: nil))
        let id = try await world.library.requestDeletion(ofApps: nil, at: world.at(10))
        let failures = Atomic(0)
        let measure: @Sendable (URL) async throws -> SoundContent = { url in
            if failures.add(1, ordering: .relaxed).oldValue < 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
            return try await SoundRecorder.measure(url)
        }
        // Each failure of the disk alone counts for nothing, however often and long.
        for _ in 0..<4 {
            failures.store(0, ordering: .relaxed)
            await SoundRecorder.endSoundsLeftUnended(in: world.library, measure: measure)
        }
        #expect(try await sounds(world).first?.endDate == nil)
        #expect(try await world.library.runDeletions()[id]?.problems.contains(.soundBeingRecorded) == true)
        try await world.library.commit()
        #expect(try world.raw.query("SELECT rowsGone FROM deletion WHERE id = ?", [id]) { $0.integer(0) } == [0])
        await SoundRecorder.endSoundsLeftUnended(in: world.library, measure: measure)
        let ended = try #require(try await sounds(world).first)
        #expect(abs(try #require(ended.endDate).timeIntervalSince(world.at(20))) < 0.1, "\(String(describing: ended.endDate))")
        try await world.library.retryDeletions()
        try #require(try await world.library.runDeletions()[id]).requireComplete()
        let kept = try #require(try await sounds(world).first)
        #expect(kept.startDate < world.at(10) && kept.startDate > world.at(9.8))
        try await world.library.close()
    }

    /// A pass that a quit stops before the rows of the old recordings are gone has not reached
    /// its cutoff, and one that removed them has, whatever its clean-up met.
    @Test func aPassReachesItsCutoffOnlyWhenTheRowsAreGone() async throws {
        let world = try await RetentionWorld()
        for index in 0..<2_500 {
            try await world.library.insert(EventRecord(kind: "test", deviceID: world.device, date: world.at(-3_000 + Double(index)), identifier: nil, value: "{}", source: "test"))
        }
        await world.library.endDeletions { $0 == .oldRows }
        #expect(await world.library.runDeletions([], before: world.at(0)).reachedCutoff == false)
        try await world.library.close()
        let reopened = try await RetentionWorld(reopening: world.location)
        try await reopened.library.commit()
        try reopened.raw.execute("""
            INSERT INTO fileToRemove (path) VALUES ('\(reopened.location.chunksDirectory.lastPathComponent)/gone.mov');
            CREATE TRIGGER stop BEFORE DELETE ON fileToRemove BEGIN SELECT RAISE(ABORT, 'stopped'); END;
            """)
        let pass = await reopened.library.runDeletions([], before: reopened.at(0))
        #expect(pass.reachedCutoff && !pass.old.isComplete, "\(pass.old)")
        #expect(try reopened.raw.query("SELECT COUNT(*) FROM event WHERE date < ?", [reopened.at(0)]) { $0.integer(0) } == [0])
        try await reopened.library.close()
    }

    /// The age pass deletes the typing that names no app before the window in front that tells
    /// whose it is, even when a turn has room for only some of the old rows.
    @Test func oldTypingGoesBeforeTheWindowThatTellsWhoseItIs() async throws {
        let world = try await RetentionWorld()
        let window = try await world.recordWindow(titled: "front", from: -3_000, to: -10)
        let device = world.device
        for index in 0..<1_999 {
            try await world.library.insert(EventRecord(
                kind: "test", deviceID: device, date: world.at(-2_900 + Double(index)), identifier: nil, value: "{}", source: "test"
            ))
        }
        try await world.library.insert(EventRecord(
            kind: InputEventRecorder.typedTextKind, deviceID: device, date: world.at(-20), identifier: nil, value: #"{"text":"anonymous","duration":1}"#, source: "test"
        ))
        try await world.library.commit()
        func typingCount() throws -> [Int64] {
            try world.raw.query("SELECT COUNT(*) FROM event WHERE kind = ?", [InputEventRecorder.typedTextKind], map: { $0.integer(0) })
        }
        #expect(try typingCount() == [1])
        // The typing stays while its window is there; the window goes once the typing has.
        var turns = 0
        while true {
            turns += 1
            let turn = try await world.library.deleteRows(before: world.at(0), atMost: 10)
            if try typingCount() != [0] { #expect(try await world.span(window) != nil) }
            if !turn.hasMore || turns >= 10 { break }
        }
        #expect(turns > 1)
        #expect(try typingCount() == [0])
        #expect(try await world.span(window) == nil)
        try await world.library.close()
    }

    /// A number is never given again to a later request: a told problem of one request does not
    /// mark a later one told.
    @Test func aRequestNumberIsNeverGivenAgain() async throws {
        let world = try await RetentionWorld()
        let first = try await world.library.requestDeletion(ofApps: ["excluded"], at: world.at(0))
        try await world.library.runDeletions()[first]?.requireComplete()
        let second = try await world.library.requestDeletion(ofApps: ["excluded"], at: world.at(1))
        #expect(second > first)
        try await world.library.close()
    }

    /// The problem of a request cannot be stored with it: it is told all the same, once, and
    /// Try Again forgets it.
    @Test func aProblemThatCannotBeStoredIsToldAllTheSame() async throws {
        let world = try await RetentionWorld()
        try await world.recordTyping("typed", at: -5, for: 1)
        try await world.library.commit()
        try world.raw.execute("""
            CREATE TRIGGER stop BEFORE DELETE ON event BEGIN SELECT RAISE(ABORT, 'stopped'); END;
            CREATE TRIGGER stopNote BEFORE UPDATE ON deletion BEGIN SELECT RAISE(ABORT, 'stopped'); END;
            """)
        let id = try await world.library.requestDeletion(ofApps: ["com.example.editor"], at: world.at(0))
        let deletion = try #require(try await world.library.runDeletions()[id])
        #expect(!deletion.isComplete)
        #expect(try world.raw.query("SELECT problem FROM deletion") { $0.optionalText(0) } == [nil])
        let untold = try await world.library.untoldDeletionProblems()
        #expect(untold.map(\.request) == [id] && !untold.flatMap(\.problems).isEmpty)
        try await world.library.markTold(untold)
        #expect(try await world.library.untoldDeletionProblems().isEmpty)
        try world.raw.execute("DROP TRIGGER stop; DROP TRIGGER stopNote")
        try await world.library.retryDeletions()
        try #require(try await world.library.runDeletions()[id]).requireComplete()
        #expect(try await world.typedTexts().isEmpty)
        try await world.library.close()
    }

    /// A use of the microphone stored by an earlier version names its app only by its
    /// identifier, or with a blank one: deletion and playback find the app by the same rule.
    @Test(arguments: [(#"{}"#, "excluded"), (#"{"bundleID":""}"#, "excluded"), (#"{"bundleID":"other"}"#, "excluded")])
    func olderUsesFindTheirAppAsPlaybackDoes(value: String, identifier: String) async throws {
        let world = try await RetentionWorld()
        let sound = try await world.recordSound(.microphone, from: 0, for: 20)
        try await world.library.insert(SpanRecord(
            kind: AudioStateSource.inputUseKind, deviceID: world.device, startDate: world.at(5), endDate: world.at(10), resolution: 0,
            identifier: identifier, value: value, source: "test"
        ))
        let isMasked = try await !excludedSoundUse(world, from: world.at(6), to: world.at(7)).isEmpty
        let isNamed = !value.contains("other")
        #expect(isMasked == isNamed)
        let id = try await world.library.requestDeletion(ofApps: ["excluded"], at: world.at(30))
        try #require(try await world.library.runDeletions()[id]).requireComplete()
        let kept = try await sounds(world).filter { $0.track == .microphone }
        #expect((kept.map(\.id) != [sound.id]) == isMasked, "\(kept.map { [$0.startDate.timeIntervalSince(world.at(0)), $0.endDate?.timeIntervalSince(world.at(0))] })")
        try await world.library.close()
    }

    /// A turn of clearing that fails is undone whole: a movie that capture had not sealed is
    /// back in the library, and still waits to be sealed.
    @Test func aClearingTurnUndoneKeepsAnUnsealedMovieWaiting() async throws {
        let world = try await RetentionWorld()
        let path = world.location.chunkRelativePath(id: 1, startDate: world.at(0))
        try await world.library.insert(ChunkRecord(id: 1, relativePath: path, displayID: 1, width: 10, height: 10, startDate: world.at(0)))
        try await world.library.insert(FrameRecord(id: 1, date: world.at(1), chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        world.library.waitingChunks.withLock { $0.chunks[1] = .init(startDate: world.at(0), relativePath: path, content: nil) }
        try await world.recordTyping("typed", at: 2, for: 1)
        try await world.library.commit()
        try world.raw.execute("CREATE TRIGGER stop BEFORE DELETE ON event BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        await #expect(throws: (any Error).self, performing: { try await world.library.deleteRows(before: world.at(10), atMost: 10, clearing: []) })
        #expect(try world.raw.query("SELECT COUNT(*) FROM frame WHERE id = 1") { $0.integer(0) } == [1])
        #expect(world.library.waitingChunks.withLock { $0.chunks[1] != nil })
        try await world.library.close()
    }
}
