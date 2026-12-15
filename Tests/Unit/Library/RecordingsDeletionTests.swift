import Foundation
import Testing
@testable import App

/// The disk and database must agree even when only part of the deletion can finish.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct RecordingsDeletionTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func make() async throws -> (Library, URL, URL) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        try await library.insert(ChunkRecord(id: 1, relativePath: "one.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        let sound = try await library.beginSound(.system, at: start)
        try await library.endSound(id: sound.id, at: start.addingTimeInterval(1), byteCount: 1)
        let movie = location.chunkURL(relativePath: "one.mov")
        let audio = location.soundURL(relativePath: sound.relativePath)
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in [movie, audio] { try Data([1]).write(to: file) }
        return (library, movie, audio)
    }

    @Test(arguments: ["ABORT", "ROLLBACK"]) func theRecordsAndBothFileNamesCommitTogetherOrNotAtAll(action: String) async throws {
        let (library, movie, audio) = try await make()
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        try database.execute("""
            INSERT INTO storeApplication (bundleID, storefront, askedDate, expiryDate, name)
                VALUES ('com.example.notes', 'us', 0, 1, 'Notes');
            CREATE TRIGGER stop BEFORE DELETE ON storeApplication BEGIN SELECT RAISE(\(action), 'stopped'); END;
            """)
        let failure = await library.deleteAll()
        #expect(failure.commit == .none && failure.deleted == .zero)
        #expect(failure.problems.contains { if case .recordsNotDeleted = $0 { true } else { false } })
        #expect(try database.query("SELECT path FROM fileToRemove") { $0.text(0) }.isEmpty)
        #expect(try await library.frame(id: 1) != nil)
        for file in [movie, audio] { #expect(FileManager.default.fileExists(atPath: file.path)) }
        try database.execute("DROP TRIGGER stop")
        let retry = await library.deleteAll()
        try retry.requireComplete()
        let deleted = retry.deleted
        #expect(deleted.frames == 1 && deleted.chunks == 1 && deleted.sounds == 1 && deleted.applications == 1)
        #expect(try await library.storeApplications().isEmpty)
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        #expect(try database.query("PRAGMA freelist_count") { $0.integer(0) } == [0])
        #expect(await library.deleteAll().deleted == .zero)
        try await library.close()
    }

    /// A reader holding the old snapshot stops the checkpoint after the row commit.
    @Test(arguments: [false, true]) func aBlockedCheckpointLeavesBothFilesListedUntilAnEmptyPass(all: Bool) async throws {
        let (library, movie, audio) = try await make()
        let reader = try SQLiteDatabase(url: library.location.databaseURL)
        try reader.execute("BEGIN; SELECT id FROM chunk")
        let cutoff = start.addingTimeInterval(2)
        let failure = all ? await library.deleteAll() : await library.purge(before: cutoff)
        #expect(failure.commit == .complete && failure.deleted.frames == 1 && failure.deleted.sounds == 1 && failure.remaining == .zero)
        #expect(failure.problems.filter { if case .checkpointBlocked(count: 2) = $0 { true } else { false } }.count == 1)
        #expect(failure.problems.count == 1)
        try reader.execute("ROLLBACK")
        #expect(try reader.query("SELECT path FROM fileToRemove") { $0.text(0) }.count == 2)
        #expect(try await library.frame(id: 1) == nil)
        for file in [movie, audio] { #expect(FileManager.default.fileExists(atPath: file.path)) }
        let retry = await library.purge(before: cutoff)
        #expect(retry.isComplete && retry.deleted == .zero)
        #expect(try reader.query("SELECT path FROM fileToRemove") { $0.text(0) }.isEmpty)
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        try await library.close()
    }

    enum Kind: CaseIterable { case age, all, app }

    private func delete(_ kind: Kind, in library: Library) async -> RecordingsDeletion {
        switch kind {
        case .age: await library.purge(before: start.addingTimeInterval(120))
        case .all: await library.deleteAll()
        case .app: await library.deleteRecordings(ofApps: ["excluded"])
        }
    }

    /// Records a window and a text of its own in the library, and returns its database's
    /// file and log.
    private func recordText(in library: Library, at location: LibraryLocation) async throws -> (file: URL, log: URL) {
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: start, endDate: start.addingTimeInterval(60), resolution: 0,
            value: StateReading.encoded(NowPlayingValue(bundleID: "excluded", title: "zyzzyva song")), source: "Tests"
        ))
        try await library.commit()
        let file = location.databaseURL
        return (file, URL(filePath: file.path + "-wal"))
    }

    private func holdsText(_ url: URL) throws -> Bool { try Data(contentsOf: url).range(of: Data("zyzzyva".utf8)) != nil }

    /// The log of writes keeps the pages written before a deletion until it is emptied.
    @Test(arguments: Kind.allCases) func aDeletionLeavesNothingInTheLogOfWrites(_ kind: Kind) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let (file, log) = try await recordText(in: library, at: location)
        #expect(try holdsText(log))
        try await delete(kind, in: library).requireComplete()
        #expect(try !holdsText(file))
        #expect(try Data(contentsOf: log).isEmpty)
        try await library.close()
    }

    /// The app ended while another program read the log, or before a deletion had emptied it.
    /// The next opening empties it.
    @Test func openingEmptiesALogThatADeletionLeft() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let (file, log) = try await recordText(in: library, at: location)
        let reader = try SQLiteDatabase(url: file)
        try reader.execute("BEGIN; SELECT id FROM span")
        #expect(await delete(.all, in: library).deleted.spans == 1)
        #expect(try holdsText(log))
        // The folder as the end of the app leaves it.
        let copy = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: copy.directory, withIntermediateDirectories: true)
        let copiedLog = URL(filePath: copy.databaseURL.path + "-wal")
        try FileManager.default.copyItem(at: file, to: copy.databaseURL)
        try FileManager.default.copyItem(at: log, to: copiedLog)
        let reopened = try Library(location: copy)
        #expect(try !holdsText(copy.databaseURL) && !holdsText(copiedLog))
        try await reopened.close()
        try reader.execute("ROLLBACK")
        try await library.close()
    }

    @Test func retentionCountsTheAppInformationThatOnlyExpiredRecordsNamed() async throws {
        let (library, _, _) = try await make()
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        try database.execute("""
            INSERT INTO storeApplication (bundleID, storefront, askedDate, expiryDate, name)
                VALUES ('com.example.notes', 'us', 0, 1, 'Notes');
            """)
        let result = await library.purge(before: .distantPast)
        #expect(result.isComplete && result.deleted == RecordingsDeletion.Counts(applications: 1))
        #expect(try await library.storeApplications().isEmpty)
        try await library.close()
    }

    @Test func theUnlinkAndJournalFailuresAreBothReported() async throws {
        let (library, movie, audio) = try await make()
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        let folder = library.location.chunkURL(relativePath: "folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try database.execute("""
            INSERT INTO fileToRemove VALUES ('Chunks/folder');
            CREATE TRIGGER stop BEFORE DELETE ON fileToRemove BEGIN SELECT RAISE(ABORT, 'stopped'); END
            """)
        let failure = await library.deleteAll()
        #expect(failure.problems.contains { if case .filesNotRemoved(1, _) = $0 { true } else { false } })
        #expect(failure.problems.contains { if case .journalNotUpdated = $0 { true } else { false } })
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        try database.execute("DROP TRIGGER stop")
        try FileManager.default.removeItem(at: folder)
        try await library.finishDeletingRecordings(deleted: failure.deleted).requireComplete()
        #expect(try database.query("SELECT path FROM fileToRemove") { $0.text(0) }.isEmpty)
        try await library.close()
    }

    @Test func anIndexFailureDoesNotKeepTheMoviesOrPreventRetry() async throws {
        let (library, movie, audio) = try await make()
        let other = WordIndex(directory: library.location.wordIndexDirectory)
        try await other.bringUpToDate(with: library)
        let failure = await library.deleteAll()
        #expect(failure.deleted.frames == 1 && failure.remaining == .zero)
        #expect(failure.problems.contains { if case .wordIndexNotUpdated = $0 { true } else { false } })
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        await other.close()
        try await library.finishDeletingRecordings(deleted: failure.deleted).requireComplete()
        try await library.close()
    }

    @Test func reusedRowIdentifiersNeverClaimAnOldMovieOrSound() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        let library = try Library(location: location)
        let path = location.chunkRelativePath(id: 1, startDate: start)
        try await library.insert(ChunkRecord(id: 1, relativePath: path, displayID: 1, width: 128, height: 128, startDate: start))
        let movie = try await ChunkWriter(url: location.chunkURL(relativePath: path), width: 128, height: 128)
        let index = try await movie.append(TestImages.pixelBuffer(width: 128, height: 128) { _ in })
        try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: index, windowSpanID: nil))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: try await movie.finish())
        let sound = try await library.beginSound(.system, at: start)
        let audio = try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
        try await audio.append([Float](repeating: 0.25, count: SoundTrack.sampleRate * 2))
        try await library.endSound(id: sound.id, at: start.addingTimeInterval(2), byteCount: await audio.finish())
        let reader = try SQLiteDatabase(url: location.databaseURL)
        try reader.execute("BEGIN; SELECT id FROM chunk")
        let deletion = await library.deleteAll()
        #expect(deletion.commit == .complete && !deletion.isComplete)
        let next = try await library.beginSound(.system, at: start)
        let nextPath = location.chunkRelativePath(id: 1, startDate: start)
        try await library.insert(ChunkRecord(id: 1, relativePath: nextPath, displayID: 1, width: 128, height: 128, startDate: start))
        #expect(next.id == sound.id && next.relativePath != sound.relativePath && nextPath != path)
        try reader.execute("ROLLBACK")
        #expect(try reader.query("SELECT path FROM fileToRemove") { $0.text(0) }.count == 2)
        try await library.close()
        let reopened = try await Library.open(at: { location }, device: { DeviceIdentity(identifier: "TEST", model: "Test1,1") })
        #expect(try await reopened.sounds(from: .distantPast, to: .distantFuture).isEmpty)
        #expect(try reader.query("SELECT id FROM chunk") { $0.integer(0) }.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: location.soundURL(relativePath: sound.relativePath).path))
        #expect(!FileManager.default.fileExists(atPath: location.chunkURL(relativePath: path).path))
        try await reopened.close()
    }

    /// A sound that cannot be read is kept and ends, so that nothing takes it for one that is
    /// still being recorded.
    @Test func anUnreadableSoundSurvivesRecoveryButAnEmptyOneDoesNot() async throws {
        let (library, _, _) = try await make()
        let unreadable = try await library.beginSound(.system, at: start)
        let empty = try await library.beginSound(.system, at: start)
        let url = library.location.soundURL(relativePath: unreadable.relativePath)
        try Data([1, 2, 3]).write(to: url)
        try Data().write(to: library.location.soundURL(relativePath: empty.relativePath))
        await SoundRecorder.endInterruptedSounds(in: library)
        #expect(try await library.unendedSounds().isEmpty)
        let sounds = try await library.sounds(from: .distantPast, to: .distantFuture)
        #expect(!sounds.contains { $0.id == empty.id })
        let end = try #require(sounds.first { $0.id == unreadable.id }?.endDate)
        #expect(end > start && end < start + 1)
        #expect(try Data(contentsOf: url) == Data([1, 2, 3]))
        try await library.close()
    }

    /// What was said in a sound was transcribed while it was recorded. It stays when the file is
    /// lost, or holds nothing, at the next launch.
    @Test(arguments: [false, true]) func aTranscriptSurvivesTheLossOfItsSoundFile(isEmpty: Bool) async throws {
        let (library, _, _) = try await make()
        let device = try await library.deviceID(identifier: "TEST", model: "Test1,1")
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.prepareSpeech(for: testSpeechProvenance)
        let said = HeardSpeech(startDate: start + 10, endDate: start + 12, text: "harbor plans")
        try await library.setSpeech(
            [said], in: 0..<(30 * SoundTrack.sampleRate), of: sound, deviceID: device, provenance: testSpeechProvenance, source: "test"
        )
        if isEmpty { try Data().write(to: library.location.soundURL(relativePath: sound.relativePath)) }
        await SoundRecorder.endInterruptedSounds(in: library)
        #expect(try await library.unendedSounds().isEmpty)
        let kept = try #require(try await library.sounds(from: start + 11, to: start + 12).first { $0.id == sound.id })
        #expect(kept.endDate == start + 12)
        #expect(try await library.spans(from: start, to: start + 30, kinds: [SpanRecord.speechKind]).count == 1)
        try await library.close()
    }

    @Test func aSharedPathAndLiveSoundSurviveJournalRetries() async throws {
        let (library, movie, audio) = try await make()
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        let later = start.addingTimeInterval(20)
        try await library.insert(ChunkRecord(id: 2, relativePath: "one.mov", displayID: 1, width: 10, height: 10, startDate: later))
        try database.execute("INSERT INTO fileToRemove SELECT 'Sounds/' || relativePath FROM soundFile")
        try await library.purge(before: start.addingTimeInterval(0.5)).requireComplete()
        try await library.purge(before: start.addingTimeInterval(0.5)).requireComplete()
        #expect(try await library.frame(id: 1) == nil)
        for file in [movie, audio] { #expect(FileManager.default.fileExists(atPath: file.path)) }
        try await library.close()
    }

    @Test func linksInTheTreesAndInTheJournalAreNeverFollowedOrRemoved() async throws {
        let (library, _, _) = try await make()
        let location = library.location
        try await library.close()
        let manager = FileManager.default
        let outside = location.directory.appending(path: "outside")
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        let file = outside.appending(path: "keep.mov")
        try Data([5]).write(to: file)
        let link = location.chunkURL(relativePath: "day")
        try manager.createSymbolicLink(at: link, withDestinationURL: outside)
        let leaf = location.chunkURL(relativePath: "link.mov")
        try manager.createSymbolicLink(at: leaf, withDestinationURL: file)
        let old = location.directory.appending(path: "saved")
        try manager.moveItem(at: location.soundsDirectory, to: old)
        try manager.createSymbolicLink(atPath: location.soundsDirectory.path, withDestinationPath: outside.path)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("INSERT INTO fileToRemove VALUES ('Chunks/day/keep.mov'), ('Chunks/link.mov'), ('Sounds/keep.mov')")
        let reopened = try Library(location: location)
        try await reopened.purge(before: .distantPast).requireComplete()
        for name in [link, leaf, location.soundsDirectory] {
            #expect(try manager.destinationOfSymbolicLink(atPath: name.path).isEmpty == false)
        }
        #expect(try Data(contentsOf: file) == Data([5]))
        try await reopened.close()
    }

    @Test func aBusyOpeningCheckpointDefersTheWalkUntilTheNextPass() async throws {
        let (library, _, _) = try await make()
        let location = library.location
        try await library.close()
        let folder = location.chunkURL(relativePath: "lost/day")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lost = folder.appending(path: "lost.mov")
        try Data([3]).write(to: lost)
        let reader = try SQLiteDatabase(url: location.databaseURL)
        try reader.execute("BEGIN; SELECT id FROM chunk")
        let writer = try SQLiteDatabase(url: location.databaseURL)
        try writer.execute("UPDATE chunk SET byteCount = 42")
        let reopened = try Library(location: location)
        #expect(FileManager.default.fileExists(atPath: lost.path))
        try reader.execute("ROLLBACK")
        let path = location.chunkRelativePath(id: 2, startDate: start)
        try await reopened.insert(ChunkRecord(id: 2, relativePath: path, displayID: 1, width: 128, height: 128, startDate: start))
        let movie = try await ChunkWriter(url: location.chunkURL(relativePath: path), width: 128, height: 128)
        _ = try await movie.append(TestImages.pixelBuffer(width: 128, height: 128) { _ in })
        let sound = try await reopened.beginSound(.system, at: start)
        let audio = try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
        try await audio.append([Float](repeating: 0.25, count: SoundTrack.sampleRate * 2))
        try await reopened.purge(before: .distantPast).requireComplete()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let size = try await movie.finish()
        let audioSize = try await audio.finish()
        #expect(size > 0 && audioSize > 0)
        try await reopened.sealChunk(id: 2, frameCount: 1, byteCount: size)
        try await reopened.endSound(id: sound.id, at: start.addingTimeInterval(2), byteCount: audioSize)
        try await reopened.close()
    }

    @Test func openingRemovesOnlyUnreferencedMoviesAndSoundsEvenWithoutAList() async throws {
        let (library, movie, audio) = try await make()
        let location = library.location
        try await library.close()
        let lost = [location.chunkURL(relativePath: "lost.mov"), audio.deletingLastPathComponent().appending(path: "lost.m4a")]
        let other = location.directory.appending(path: "keep.mov")
        // A day's folder whose last movie went, and one that still holds a movie.
        let emptied = location.chunksDirectory.appending(path: "2026-01/05")
        let lostInDay = location.chunksDirectory.appending(path: "2026-01/06/lost.mov")
        try FileManager.default.createDirectory(at: emptied, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lostInDay.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in lost + [other, lostInDay] { try Data([2]).write(to: file) }
        let reopened = try Library(location: location)
        for file in lost + [lostInDay] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        for file in [movie, audio, other] { #expect(FileManager.default.fileExists(atPath: file.path)) }
        // Folders left with no file go; the folders of files that stay are kept.
        #expect(!FileManager.default.fileExists(atPath: location.chunksDirectory.appending(path: "2026-01").path))
        #expect(FileManager.default.fileExists(atPath: audio.deletingLastPathComponent().path))
        try await reopened.close()
    }
}
