import Foundation
import Synchronization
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
            CREATE TRIGGER stop BEFORE DELETE ON soundFile BEGIN SELECT RAISE(\(action), 'stopped'); END;
            """)
        let failure = await library.deleteAll()
        #expect(failure.problem == .notDeleted && failure.deleted == .zero)
        #expect(try database.query("SELECT path FROM fileToRemove") { $0.text(0) }.isEmpty)
        #expect(try await library.frame(id: 1) != nil)
        for file in [movie, audio] { #expect(FileManager.default.fileExists(atPath: file.path)) }
        try database.execute("DROP TRIGGER stop")
        let retry = await library.deleteAll()
        try retry.requireComplete()
        let deleted = retry.deleted
        #expect(deleted.frames == 1 && deleted.chunks == 1 && deleted.sounds == 1)
        #expect(try await library.storeApplications().isEmpty)
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        #expect(try database.query("PRAGMA freelist_count") { $0.integer(0) } == [0])
        #expect(await library.deleteAll().deleted == .zero)
        try await library.close()
    }

    /// A reader that holds the old snapshot keeps neither the files nor the deletion from
    /// finishing: the commit that stopped naming the files is on the disk before they go. The
    /// log of writes is emptied once the reader is gone.
    @Test(arguments: [false, true]) func aReaderThatStaysKeepsNoFile(all: Bool) async throws {
        let (library, movie, audio) = try await make()
        let reader = try SQLiteDatabase(url: library.location.databaseURL)
        try reader.execute("BEGIN; SELECT id FROM chunk")
        let cutoff = start.addingTimeInterval(2)
        let deletion = all ? await library.deleteAll() : await library.purge(before: cutoff)
        try deletion.requireComplete()
        #expect(deletion.deleted.frames == 1 && deletion.deleted.sounds == 1)
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        #expect(try reader.query("SELECT COUNT(*) FROM chunk") { $0.integer(0) } == [1])
        try reader.execute("ROLLBACK")
        #expect(try reader.query("SELECT path FROM fileToRemove") { $0.text(0) }.isEmpty)
        #expect(try reader.query("SELECT COUNT(*) FROM deletion") { $0.integer(0) } == [0])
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
        let result = await library.purge(before: start.addingTimeInterval(120))
        #expect(result.isComplete && result.deleted.frames == 1)
        #expect(try await library.storeApplications().isEmpty)
        try await library.close()
    }

    @Test func theUnlinkAndJournalFailuresAreBothReported() async throws {
        let (library, movie, audio) = try await make()
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        let folder = library.location.chunkURL(relativePath: "folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try database.execute("""
            INSERT INTO fileToRemove (path) VALUES ('Chunks/folder');
            CREATE TRIGGER stop BEFORE DELETE ON fileToRemove BEGIN SELECT RAISE(ABORT, 'stopped'); END
            """)
        let failure = await library.deleteAll()
        #expect(failure.problem == .filesNotRemoved && failure.deleted.frames == 1)
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        try database.execute("DROP TRIGGER stop")
        try FileManager.default.removeItem(at: folder)
        // The same request goes on, with nothing more to clear.
        let again = try await library.runDeletions()
        #expect(again.count == 1)
        try #require(again.values.first).requireComplete()
        #expect(try database.query("SELECT path FROM fileToRemove") { $0.text(0) }.isEmpty)
        #expect(try database.query("SELECT COUNT(*) FROM deletion") { $0.integer(0) } == [0])
        try await library.close()
    }

    @Test func anIndexFailureDoesNotKeepTheMoviesOrPreventRetry() async throws {
        let (library, movie, audio) = try await make()
        let other = WordIndex(directory: library.location.wordIndexDirectory)
        try await other.bringUpToDate(with: library)
        let failure = await library.deleteAll()
        #expect(failure.deleted.frames == 1 && failure.problems == [.searchIndexNotUpdated])
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        // The problem is kept with the request, whose rows are gone, to be told.
        #expect(try await library.untoldDeletionProblems().map(\.problems) == [[.searchIndexNotUpdated]])
        #expect(try await library.pendingDeletions().map(\.rowsGone) == [true])
        await other.close()
        // Try Again only finishes the clean-up.
        try await library.retryDeletions()
        let retry = try #require(try await library.runDeletions().values.first)
        try retry.requireComplete()
        #expect(retry.deleted == .zero)
        #expect(try await library.pendingDeletions().isEmpty)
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
        try await library.deleteAll().requireComplete()
        let next = try await library.beginSound(.system, at: start)
        let nextPath = location.chunkRelativePath(id: 1, startDate: start)
        try await library.insert(ChunkRecord(id: 1, relativePath: nextPath, displayID: 1, width: 128, height: 128, startDate: start))
        #expect(next.id == sound.id && next.relativePath != sound.relativePath && nextPath != path)
        try reader.execute("ROLLBACK")
        #expect(try reader.query("SELECT path FROM fileToRemove") { $0.text(0) }.isEmpty)
        try await library.close()
        let reopened = try await Library.open(at: { location }, device: { DeviceIdentity(identifier: "TEST", model: "Test1,1") })
        #expect(try await reopened.sounds(from: .distantPast, to: .distantFuture).isEmpty)
        #expect(try reader.query("SELECT id FROM chunk") { $0.integer(0) }.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: location.soundURL(relativePath: sound.relativePath).path))
        #expect(!FileManager.default.fileExists(atPath: location.chunkURL(relativePath: path).path))
        try await reopened.close()
    }

    /// A sound that cannot be read is left to the recorder, which tries again.
    @Test func anUnreadableSoundSurvivesRecoveryButAnEmptyOneDoesNot() async throws {
        let (library, _, _) = try await make()
        let unreadable = try await library.beginSound(.system, at: start)
        let empty = try await library.beginSound(.system, at: start)
        let url = library.location.soundURL(relativePath: unreadable.relativePath)
        try Data([1, 2, 3]).write(to: url)
        try Data().write(to: library.location.soundURL(relativePath: empty.relativePath))
        await SoundRecorder.endInterruptedSounds(in: library)
        #expect(try await library.unendedSounds().map(\.id) == [unreadable.id])
        #expect(await library.takeSoundsLeftUnended().map(\.record.id) == [unreadable.id])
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
        try database.execute("INSERT INTO fileToRemove (path) SELECT 'Sounds/' || relativePath FROM soundFile")
        // The sound holds less before the cutoff than a cut keeps, so it stays whole.
        try await library.purge(before: start.addingTimeInterval(0.05)).requireComplete()
        try await library.purge(before: start.addingTimeInterval(0.05)).requireComplete()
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
        try database.execute("INSERT INTO fileToRemove (path) VALUES ('Chunks/day/keep.mov'), ('Chunks/link.mov'), ('Sounds/keep.mov')")
        let reopened = try Library(location: location)
        try await reopened.purge(before: .distantPast).requireComplete()
        for name in [link, leaf, location.soundsDirectory] {
            #expect(try manager.destinationOfSymbolicLink(atPath: name.path).isEmpty == false)
        }
        #expect(try Data(contentsOf: file) == Data([5]))
        try await reopened.close()
    }

    /// A file that no row names and no list holds stays through every pass of deletions, and
    /// so does one being written.
    @Test func aFileThatNoRowNamesAtOpeningStaysThroughDeletions() async throws {
        let (library, _, _) = try await make()
        let location = library.location
        try await library.close()
        let lost = try unnamedFile(location.chunkRelativePath(id: 99, startDate: start), in: location)
        let reopened = try Library(location: location)
        #expect(FileManager.default.fileExists(atPath: lost.path))
        let path = location.chunkRelativePath(id: 2, startDate: start)
        try await reopened.insert(ChunkRecord(id: 2, relativePath: path, displayID: 1, width: 128, height: 128, startDate: start))
        let movie = try await ChunkWriter(url: location.chunkURL(relativePath: path), width: 128, height: 128)
        _ = try await movie.append(TestImages.pixelBuffer(width: 128, height: 128) { _ in })
        let sound = try await reopened.beginSound(.system, at: start)
        let audio = try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
        try await audio.append([Float](repeating: 0.25, count: SoundTrack.sampleRate * 2))
        _ = await reopened.runDeletions([])
        try await reopened.purge(before: .distantPast).requireComplete()
        #expect(FileManager.default.fileExists(atPath: lost.path))
        let size = try await movie.finish()
        let audioSize = try await audio.finish()
        #expect(size > 0 && audioSize > 0)
        try await reopened.sealChunk(id: 2, frameCount: 1, byteCount: size)
        try await reopened.endSound(id: sound.id, at: start.addingTimeInterval(2), byteCount: audioSize)
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT COUNT(*) FROM fileToRemove") { $0.integer(0) } == [0])
        try await reopened.close()
    }

    @Test func openingKeepsMoviesAndSoundsThatNoRowNamesAndRemovesEmptyFolders() async throws {
        let (library, movie, audio) = try await make()
        let location = library.location
        try await library.close()
        let lost = [
            try unnamedFile(location.chunkRelativePath(id: 98, startDate: start), in: location),
            try unnamedFile(location.soundRelativePath(id: 98, startDate: start), in: location, sound: true),
        ]
        let other = location.directory.appending(path: "keep.mov")
        // A day's folder whose last movie went, and one that holds a movie no row names.
        let emptied = location.chunksDirectory.appending(path: "2026-01/05")
        let lostInDay = location.chunksDirectory.appending(path: "2026-01/06/7-\(UUID().uuidString.lowercased()).mov")
        try FileManager.default.createDirectory(at: emptied, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lostInDay.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in lost + [other, lostInDay] { try Data([2]).write(to: file) }
        let reopened = try Library(location: location)
        _ = await reopened.runDeletions([])
        try await reopened.purge(before: .distantPast).requireComplete()
        for file in lost + [lostInDay, movie, audio, other] { #expect(FileManager.default.fileExists(atPath: file.path)) }
        // Folders found with no file go; the folders of files that stay are kept.
        #expect(!FileManager.default.fileExists(atPath: emptied.path))
        #expect(FileManager.default.fileExists(atPath: lostInDay.deletingLastPathComponent().path))
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT COUNT(*) FROM fileToRemove") { $0.integer(0) } == [0])
        try await reopened.close()
    }

    // MARK: A library put back from a backup

    /// Writes a movie, or with `sound` a sound, at `relativePath` that no row names, with its
    /// creation and last change at `date` when one is given.
    @discardableResult
    private func unnamedFile(_ relativePath: String, in location: LibraryLocation, sound: Bool = false, dated date: Date? = nil) throws -> URL {
        let url = sound ? location.soundURL(relativePath: relativePath) : location.chunkURL(relativePath: relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([4]).write(to: url)
        if let date { try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path) }
        return url
    }

    /// Files beside the recordings that the library did not make: another name, another kind,
    /// a movie's name in the folder of sounds, a file outside the folders of recordings and a
    /// link with a movie's name to a file outside.
    private func strangers(in location: LibraryLocation) throws -> [URL] {
        let manager = FileManager.default
        let day = location.chunkURL(relativePath: "2026-01/06")
        let soundDay = location.soundURL(relativePath: "2026-01/06")
        for folder in [day, soundDay] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        let files = [
            day.appending(path: "notes.txt"), day.appending(path: "7.mp4"), day.appending(path: "seven-\(UUID().uuidString.lowercased()).mov"),
            soundDay.appending(path: "7-\(UUID().uuidString.lowercased()).mov"), location.directory.appending(path: "8.mov"),
        ]
        for file in files {
            try Data([6]).write(to: file)
            try manager.setAttributes([.creationDate: start, .modificationDate: start], ofItemAtPath: file.path)
        }
        let link = day.appending(path: "9-\(UUID().uuidString.lowercased()).mov")
        try manager.createSymbolicLink(at: link, withDestinationURL: files[4])
        return files + [link]
    }

    /// Copies the database's files of a closed library to `backup`, or back from it.
    private func copyDatabase(from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            let name = "Library.sqlite" + suffix
            let target = destination.appending(path: name)
            if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
            let file = source.appending(path: name)
            if manager.fileExists(atPath: file.path) { try manager.copyItem(at: file, to: target) }
        }
    }

    /// Records a movie and a sound, backs up the database, then records another movie and
    /// sound. The libraries are closed and gone on return, so that no connection holds the
    /// files of the database when they are put back.
    private func recordAfterABackup() async throws -> (LibraryLocation, URL, URL, [URL], URL) {
        let (library, movie, audio) = try await make()
        let location = library.location
        try await library.close()
        let backup = TemporaryFolder.current.appending(path: "Backup-\(UUID().uuidString)")
        try copyDatabase(from: location.directory, to: backup)
        let later = try Library(location: location)
        let newer = try await recordLater(2, at: start.addingTimeInterval(3600), in: later)
        try await later.close()
        return (location, movie, audio, newer, backup)
    }

    /// Only the database is put back from a backup: the movie and sound recorded after it stay
    /// through the opening, a pass with no cutoff, as at launch, and a pass of retention.
    @Test func aDatabasePutBackAloneKeepsTheMoviesAndSoundsRecordedAfterTheBackup() async throws {
        let (location, movie, audio, newer, backup) = try await recordAfterABackup()
        try copyDatabase(from: backup, to: location.directory)
        let reopened = try Library(location: location)
        _ = await reopened.runDeletions([])
        try await reopened.purge(before: start.addingTimeInterval(-60)).requireComplete()
        for file in newer + [movie, audio] { #expect(FileManager.default.fileExists(atPath: file.path)) }
        #expect(try await reopened.frame(id: 1) != nil)
        #expect(try await reopened.frame(id: 2) == nil)
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT COUNT(*) FROM fileToRemove") { $0.integer(0) } == [0])
        try await reopened.close()
    }

    /// Only the database is put back, and Delete All Recordings then deletes the movie and the
    /// sound recorded after the backup with the others, and nothing that the library did not
    /// make.
    @Test func deleteAllAfterADatabasePutBackAloneDeletesTheNewerMoviesAndSoundsAndNoStranger() async throws {
        let (location, movie, audio, newer, backup) = try await recordAfterABackup()
        try copyDatabase(from: backup, to: location.directory)
        let others = try strangers(in: location)
        let reopened = try Library(location: location)
        try await reopened.deleteAll().requireComplete()
        for file in newer + [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        for file in others { #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil || FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent)") }
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT (SELECT COUNT(*) FROM deletion) + (SELECT COUNT(*) FROM fileToRemove)") { $0.integer(0) } == [0])
        try await reopened.close()
    }

    /// Retention deletes a movie and a sound that no row names once they ended before the
    /// period kept, by their folder's day and their dates, and keeps one that may be newer.
    @Test func retentionDeletesUnnamedFilesThatEndedBeforeThePeriodKept() async throws {
        let (library, _, _) = try await make()
        let location = library.location
        try await library.close()
        let old = [
            try unnamedFile(location.chunkRelativePath(id: 50, startDate: start), in: location, dated: start),
            try unnamedFile(location.soundRelativePath(id: 50, startDate: start), in: location, sound: true, dated: start),
        ]
        let later = start.addingTimeInterval(10 * 86_400)
        // Its dates are as new as the backup's copy left them, and its folder is old.
        let copied = try unnamedFile(location.chunkRelativePath(id: 51, startDate: start), in: location)
        let recent = try unnamedFile(location.chunkRelativePath(id: 52, startDate: later), in: location, dated: later)
        let others = try strangers(in: location)
        let reopened = try Library(location: location)
        try await reopened.purge(before: start.addingTimeInterval(2 * 86_400)).requireComplete()
        for file in old { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        for file in [copied, recent] + others.dropLast() { #expect(FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent)") }
        try await reopened.close()
    }

    /// Deleting a period deletes a movie that no row names and that may reach into the period,
    /// whole, and keeps those from other times and the strangers.
    @Test func deletingAPeriodDeletesTheUnnamedFilesThatMayReachIntoIt() async throws {
        let (library, _, _) = try await make()
        let location = library.location
        try await library.close()
        let earlier = start.addingTimeInterval(-3 * 86_400), later = start.addingTimeInterval(3 * 86_400)
        let inside = try unnamedFile(location.chunkRelativePath(id: 60, startDate: start), in: location, dated: start.addingTimeInterval(120))
        // Begun before the period and changed last in it.
        let across = try unnamedFile(location.soundRelativePath(id: 61, startDate: start), in: location, sound: true, dated: start.addingTimeInterval(30))
        try FileManager.default.setAttributes([.creationDate: start.addingTimeInterval(-120)], ofItemAtPath: across.path)
        let before = try unnamedFile(location.chunkRelativePath(id: 62, startDate: earlier), in: location, dated: earlier)
        let after = try unnamedFile(location.chunkRelativePath(id: 63, startDate: later), in: location, dated: later)
        let others = try strangers(in: location)
        let reopened = try Library(location: location)
        let id = try #require(try await reopened.requestDeletion(from: start.addingTimeInterval(-60), to: start.addingTimeInterval(600)))
        try #require(try await reopened.runDeletions()[id]).requireComplete()
        for file in [inside, across] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        for file in [before, after] + others.dropLast() { #expect(FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent)") }
        try await reopened.close()
    }

    /// A movie and a sound that no row names were copied back today into the folder of a day
    /// 24 days ago (1 December, on Christmas): their dates are today's. Deleting ten minutes
    /// of today keeps them; deleting ten minutes of their day deletes them.
    @Test func aFileCopiedBackReachesNoLaterThanItsDay() async throws {
        let (library, _, _) = try await make()
        let location = library.location
        try await library.close()
        let now = Date()
        let day = now.addingTimeInterval(-24 * 86_400)
        let files = [
            try unnamedFile(location.chunkRelativePath(id: 80, startDate: day), in: location),
            try unnamedFile(location.soundRelativePath(id: 80, startDate: day), in: location, sound: true),
        ]
        let reopened = try Library(location: location)
        let today = try #require(try await reopened.requestDeletion(from: now.addingTimeInterval(-600), to: now, now: now))
        try #require(try await reopened.runDeletions()[today]).requireComplete()
        for file in files { #expect(FileManager.default.fileExists(atPath: file.path)) }
        let then = try #require(try await reopened.requestDeletion(from: day.addingTimeInterval(-300), to: day.addingTimeInterval(300), now: now))
        try #require(try await reopened.runDeletions()[then]).requireComplete()
        for file in files { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        try await reopened.close()
    }

    /// Deleting an app's recordings keeps a movie and a sound that no row names, since what
    /// they hold of the app cannot be known.
    @Test func deletingAnAppsRecordingsKeepsTheUnnamedFiles() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let files = try await recordApp(in: library)
        let unnamed = [
            try unnamedFile(location.chunkRelativePath(id: 70, startDate: start), in: location, dated: start),
            try unnamedFile(location.soundRelativePath(id: 70, startDate: start), in: location, sound: true, dated: start),
        ]
        // The question before the deletion asks about them; what the user kept is no problem.
        #expect(await library.deleteRecordings(ofApps: ["excluded"]).isComplete)
        for file in files { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        for file in unnamed { #expect(FileManager.default.fileExists(atPath: file.path)) }
        try await library.close()
    }

    /// The app is killed once a movie's and a sound's files are made, before anything else is
    /// committed: the copy of the folder taken then names both files, and the next opening
    /// keeps them as recordings.
    @Test func aStopRightAfterAFileIsMadeLeavesItsRow() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let path = location.chunkRelativePath(id: 1, startDate: start)
        try await library.insert(ChunkRecord(id: 1, relativePath: path, displayID: 1, width: 128, height: 128, startDate: start))
        let movie = try await ChunkWriter(url: location.chunkURL(relativePath: path), width: 128, height: 128)
        _ = try await movie.append(TestImages.pixelBuffer(width: 128, height: 128) { _ in })
        let sound = try await library.beginSound(.system, at: start)
        let audio = try await SoundFileWriter(url: location.soundURL(relativePath: sound.relativePath))
        try await audio.append([Float](repeating: 0.25, count: SoundTrack.sampleRate))
        let copy = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        try FileManager.default.copyItem(at: location.directory, to: copy.directory)
        _ = try await movie.finish()
        _ = try await audio.finish()
        try await library.close()
        let database = try SQLiteDatabase(url: copy.databaseURL)
        #expect(try database.query("SELECT relativePath FROM chunk") { $0.text(0) } == [path])
        #expect(try database.query("SELECT relativePath FROM soundFile") { $0.text(0) } == [sound.relativePath])
        let files = [copy.chunkURL(relativePath: path), copy.soundURL(relativePath: sound.relativePath)]
        for file in files { #expect(FileManager.default.fileExists(atPath: file.path)) }
        #expect(try unnamedFiles(in: copy).isEmpty)
    }

    /// The whole folder is put back from a backup taken before later recordings: it opens as
    /// it was then, and retention deletes as before.
    @Test func aWholeLibraryPutBackOpensAsItWas() async throws {
        let (location, movie, audio, newer, backup) = try await recordAfterAWholeBackup()
        try FileManager.default.removeItem(at: location.directory)
        try FileManager.default.copyItem(at: backup, to: location.directory)
        let reopened = try Library(location: location)
        _ = await reopened.runDeletions([])
        for file in [movie, audio] { #expect(FileManager.default.fileExists(atPath: file.path)) }
        for file in newer { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        #expect(try await reopened.frame(id: 1) != nil)
        #expect(try await reopened.frame(id: 2) == nil)
        try await reopened.purge(before: start.addingTimeInterval(1800)).requireComplete()
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        #expect(try await reopened.frame(id: 1) == nil)
        try await reopened.close()
    }

    /// As `recordAfterABackup()`, with the whole folder backed up.
    private func recordAfterAWholeBackup() async throws -> (LibraryLocation, URL, URL, [URL], URL) {
        let (library, movie, audio) = try await make()
        let location = library.location
        try await library.close()
        let backup = TemporaryFolder.current.appending(path: "Backup-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: location.directory, to: backup)
        let later = try Library(location: location)
        let newer = try await recordLater(2, at: start.addingTimeInterval(3600), in: later)
        try await later.close()
        return (location, movie, audio, newer, backup)
    }

    /// A deletion that stopped after its rows went still removes the files it listed, at the
    /// first pass after the opening, also with no cutoff.
    @Test func anInterruptedDeletionStillRemovesItsFiles() async throws {
        let (library, movie, audio) = try await make()
        let location = library.location
        try await library.close()
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("DELETE FROM frame WHERE chunkID = 1; DELETE FROM chunk WHERE id = 1")
        try database.run("INSERT INTO fileToRemove (path) VALUES (?)", location.pathInLibrary(ofChunk: "one.mov"))
        let reopened = try Library(location: location)
        #expect(FileManager.default.fileExists(atPath: movie.path))
        _ = await reopened.runDeletions([])
        #expect(!FileManager.default.fileExists(atPath: movie.path))
        #expect(FileManager.default.fileExists(atPath: audio.path))
        #expect(try database.query("SELECT COUNT(*) FROM fileToRemove") { $0.integer(0) } == [0])
        try await reopened.close()
    }

    // MARK: The runner

    /// Records a window of the app "excluded" in front, a sealed movie with one frame of it,
    /// and a sound of the app, and returns the files.
    private func recordApp(in library: Library) async throws -> [URL] {
        try await library.insert(frontWindow(
            id: 1, bundleID: "excluded", appName: "Excluded", windowTitle: "window", url: nil, displayID: 1,
            startDate: start, endDate: start.addingTimeInterval(60)
        ))
        let path = library.location.chunkRelativePath(id: 1, startDate: start)
        try await library.insert(ChunkRecord(id: 1, relativePath: path, displayID: 1, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 1, date: start.addingTimeInterval(1), chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        let sound = try await library.beginSound(.application("excluded"), at: start)
        try await library.endSound(id: sound.id, at: start.addingTimeInterval(1), byteCount: 1)
        let files = [library.location.chunkURL(relativePath: path), library.location.soundURL(relativePath: sound.relativePath)]
        for file in files {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        try await library.commit()
        return files
    }

    private func open(_ location: LibraryLocation) async throws -> Library {
        try await Library.open(at: { location }, device: { DeviceIdentity(identifier: "TEST", model: "Test1,1") })
    }

    /// Records a window of the app "excluded" from `date` for a minute, a sealed movie of
    /// `chunk` with one frame of it and its file, and a sound of the app and its file.
    private func recordLater(_ chunk: Int64, at date: Date, in library: Library) async throws -> [URL] {
        try await library.insert(frontWindow(
            id: chunk, bundleID: "excluded", appName: "Excluded", windowTitle: "later", url: nil, displayID: 1,
            startDate: date, endDate: date.addingTimeInterval(60)
        ))
        let path = library.location.chunkRelativePath(id: chunk, startDate: date)
        try await library.insert(ChunkRecord(id: chunk, relativePath: path, displayID: 1, width: 10, height: 10, startDate: date))
        try await library.insert(FrameRecord(id: chunk, date: date.addingTimeInterval(1), chunkID: chunk, chunkIndex: 0, windowSpanID: chunk))
        try await library.sealChunk(id: chunk, frameCount: 1, byteCount: 1)
        let sound = try await library.beginSound(.application("excluded"), at: date)
        try await library.endSound(id: sound.id, at: date.addingTimeInterval(1), byteCount: 1)
        let files = [library.location.chunkURL(relativePath: path), library.location.soundURL(relativePath: sound.relativePath)]
        for file in files {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        try await library.commit()
        return files
    }

    /// The movies and sounds on the disk that no row names.
    private func unnamedFiles(in location: LibraryLocation) throws -> [String] {
        let database = try SQLiteDatabase(url: location.databaseURL)
        let named = Set(
            try database.query("SELECT relativePath FROM chunk") { location.chunkURL(relativePath: $0.text(0)).standardizedFileURL.path }
                + database.query("SELECT relativePath FROM soundFile") { location.soundURL(relativePath: $0.text(0)).standardizedFileURL.path }
        )
        var unnamed: [String] = []
        for folder in [location.chunksDirectory, location.soundsDirectory] {
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
            while let file = files?.nextObject() as? URL {
                guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                if !named.contains(file.standardizedFileURL.path) { unnamed.append(file.path) }
            }
        }
        return unnamed
    }

    /// The app ends, or the Mac stops, after any step of a deletion: once the request is stored
    /// and before anything else, inside the pages of rows,
    /// after the records of all recordings were cleared, during the clean-up of the indexes and
    /// of the space, at the emptying of the log, and after the request was noted. The folder as
    /// it was at that step is opened again and something is recorded after the request. The
    /// next pass finishes the request, keeps what was recorded after it, and leaves no file
    /// that no row names.
    @Test(arguments: [Kind.all, .app]) func aDeletionCutOffAfterAnyStepFinishesAndKeepsLaterRecordings(_ kind: Kind) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let files = try await recordApp(in: library)
        try await event(InputEventRecorder.typedTextKind, app: "excluded", at: start + 2, in: library)
        try await library.commit()
        // A step of nil is the request stored, before the pass.
        let taken = Mutex<[(step: Library.DeletionStep?, copy: LibraryLocation)]>([])
        @Sendable func take(_ step: Library.DeletionStep?) {
            let copy = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
            do {
                try FileManager.default.copyItem(at: location.directory, to: copy.directory)
            } catch {
                Issue.record(error)
            }
            taken.withLock { $0.append((step, copy)) }
        }
        await library.endDeletions { step in
            take(step)
            return false
        }
        let id = try await library.requestDeletion(ofApps: kind == .all ? nil : ["excluded"], at: Date())
        try await library.commit()
        take(nil)
        try #require(try await library.runDeletions()[id]).requireComplete()
        try await library.close()
        let steps = Set(taken.withLock { $0.compactMap(\.step) })
        let expected: Set<Library.DeletionStep> = kind == .all
            ? [.clear, .files, .orphans, .index, .vacuum, .log, .note]
            : [.chunk, .sound, .page, .files, .orphans, .index, .vacuum, .log, .note]
        #expect(steps.isSuperset(of: expected), "\(steps)")
        #expect(taken.withLock { $0.first?.step == nil })
        for (taken, copy) in taken.withLock({ $0 }) {
            let step = taken.map { "\($0)" } ?? "stored"
            let reopened = try await open(copy)
            let later = try await recordLater(100, at: Date().addingTimeInterval(60), in: reopened)
            for result in try await reopened.runDeletions().values { try result.requireComplete() }
            #expect(try await reopened.frame(id: 1) == nil, "\(step)")
            #expect(try await reopened.frame(id: 100) != nil, "\(step)")
            #expect(try await reopened.holdsRecordings(ofApps: ["excluded"]), "\(step)")
            for file in files { #expect(!FileManager.default.fileExists(atPath: copy.directory.appending(path: file.path.replacingOccurrences(of: location.directory.path, with: "")).path), "\(step)") }
            for file in later { #expect(FileManager.default.fileExists(atPath: file.path), "\(step)") }
            #expect(try unnamedFiles(in: copy).isEmpty, "\(step)")
            let database = try SQLiteDatabase(url: copy.databaseURL)
            #expect(try database.query("SELECT (SELECT COUNT(*) FROM deletion) + (SELECT COUNT(*) FROM fileToRemove)") { $0.integer(0) } == [0], "\(step)")
            #expect(try database.query("SELECT COUNT(*) FROM event") { $0.integer(0) } == [0], "\(step)")
            try await reopened.close()
        }
    }

    private func event(_ kind: String, app: String, at date: Date, in library: Library) async throws {
        try await library.insert(EventRecord(
            kind: kind, deviceID: try await library.deviceID(identifier: "test-device", model: "Test"),
            date: date, identifier: nil, value: "{\"bundleID\":\"\(app)\"}", source: "Tests"
        ))
    }

    /// Clearing the records of all recordings fails, and so does noting that it failed. What is
    /// recorded after the request is never deleted: a request deletes only what was recorded
    /// before it, however often it runs.
    @Test func aRequestThatFailsTwiceNeverDeletesWhatCameAfterIt() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let files = try await recordApp(in: library)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("""
            CREATE TRIGGER stop BEFORE DELETE ON frame BEGIN SELECT RAISE(ABORT, 'stopped'); END;
            CREATE TRIGGER stopNote BEFORE UPDATE ON deletion BEGIN SELECT RAISE(ABORT, 'stopped'); END;
            """)
        let failure = await library.deleteAll()
        #expect(failure.problem == .notDeleted && failure.deleted == .zero)
        #expect(try database.query("SELECT COUNT(*) FROM deletion WHERE problem IS NULL") { $0.integer(0) } == [1])
        let later = try await recordLater(100, at: Date().addingTimeInterval(1), in: library)
        try database.execute("DROP TRIGGER stop; DROP TRIGGER stopNote")
        for result in try await library.runDeletions().values { try result.requireComplete() }
        #expect(try await library.frame(id: 1) == nil)
        #expect(try await library.frame(id: 100) != nil)
        for file in files { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        for file in later { #expect(FileManager.default.fileExists(atPath: file.path)) }
        try await library.close()
    }

    /// The log of writes cannot be put on the disk after a deletion committed. The deletion
    /// stands; only its files wait, and nothing else that writes fails for it. The next pass
    /// removes them.
    @Test func aDeletionThatCommittedStandsWhenItsFilesMustWait() async throws {
        let (library, movie, audio) = try await make()
        let log = URL(filePath: library.location.databaseURL.path + "-wal")
        try await library.commit()
        // The log can be written but not opened to be read, as the library opens it to put it on the disk.
        try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: log.path)
        let deletion = await library.deleteAll()
        #expect(deletion.problem == .filesNotRemoved && deletion.deleted.frames == 1 && deletion.deleted.sounds == 1)
        for file in [movie, audio] { #expect(FileManager.default.fileExists(atPath: file.path)) }
        let sound = try await library.beginSound(.system, at: Date())
        try await library.endSound(id: sound.id, at: Date().addingTimeInterval(1), byteCount: 0)
        #expect(try await library.frame(id: 1) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: log.path)
        for result in try await library.runDeletions().values { try result.requireComplete() }
        for file in [movie, audio] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        try await library.close()
    }

    /// Clearing the records of all recordings fails at the pass at launch: the request keeps
    /// its problem, which is told once, until the user answers. Try Again clears what was
    /// recorded before the request, and nothing recorded since.
    @Test func clearingThatFailsAtLaunchIsToldAndTryAgainClears() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let files = try await recordApp(in: library)
        _ = try await library.requestDeletion(ofApps: nil, at: Date())
        try await library.close()
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("CREATE TRIGGER stop BEFORE DELETE ON frame BEGIN SELECT RAISE(ABORT, 'stopped'); END")

        let reopened = try await open(location)
        #expect(try await reopened.runDeletions().values.map(\.problem) == [.notDeleted])
        let later = try await recordLater(100, at: Date().addingTimeInterval(1), in: reopened)
        let untold = try await reopened.untoldDeletionProblems()
        #expect(untold.map(\.problems) == [[.notDeleted]])
        // The app ends before the alert is answered: it is told again.
        try await reopened.close()
        let again = try await open(location)
        #expect(try await again.untoldDeletionProblems() == untold)
        try await again.markTold(untold)
        #expect(try await again.untoldDeletionProblems().isEmpty)
        // The same problem in a later pass is not told again.
        _ = try await again.runDeletions()
        #expect(try await again.untoldDeletionProblems().isEmpty)
        try database.execute("DROP TRIGGER stop")
        try await again.retryDeletions()
        for result in try await again.runDeletions().values { try result.requireComplete() }
        #expect(try await again.frame(id: 1) == nil)
        #expect(try await again.frame(id: 100) != nil)
        for file in files { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        for file in later { #expect(FileManager.default.fileExists(atPath: file.path)) }
        try await again.close()
    }

    /// The activity log could not commit what it held: the records of the apps stay, as the
    /// log would write them again, and the request says so. Try Again deletes them.
    @Test func theRecordsOfAppsWaitForTheActivityLog() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        _ = try await recordApp(in: library)
        let id = try await library.requestDeletion(ofApps: ["excluded"], at: Date())
        let held = try await library.runDeletions(mayDeleteRecordsOfApps: false)
        #expect(held[id]?.problem == .recordsNotDeleted && held[id]?.deleted == .zero)
        #expect(try await library.holdsRecordings(ofApps: ["excluded"]))
        try await library.retryDeletions()
        try #require(try await library.runDeletions()[id]).requireComplete()
        #expect(try await !library.holdsRecordings(ofApps: ["excluded"]))
        try await library.close()
    }

    /// The run before ended with a use of the microphone open. Until the activity log has ended
    /// it at launch, the use takes in all later sound, so the records of apps wait.
    @Test func theRecordsOfAppsWaitForTheLaunchRecoveryOfTheActivityLog() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        _ = try await library.recordTestSound(.microphone, at: start, samples: [Float](repeating: 0.25, count: 10 * SoundTrack.sampleRate))
        try await library.insert(SpanRecord(
            kind: AudioStateSource.inputUseKind, deviceID: device, startDate: start + 2, endDate: nil, resolution: 0,
            identifier: "1", value: #"{"bundleID":"excluded"}"#, source: "test"
        ))
        try await library.close()
        let reopened = try await open(location)
        let id = try await reopened.requestDeletion(ofApps: ["excluded"], at: Date())
        #expect(try await reopened.runDeletions()[id]?.problem == .recordsNotDeleted)
        #expect(try await reopened.sounds(from: start, to: start + 10).map(\.endDate) == [start + 10])
        try await reopened.resumeActivity(at: start + 20, deviceID: device, isPaused: false, source: "test", application: .current)
        try await reopened.retryDeletions()
        try #require(try await reopened.runDeletions()[id]).requireComplete()
        let kept = try await reopened.sounds(from: start, to: start + 10).filter { $0.track == .microphone }
        // The use ended at the last moment the run before was heard of; the sound after it stays.
        #expect(kept.count == 2 && kept.last.flatMap(\.endDate) == start + 10, "\(kept.map { [$0.startDate.timeIntervalSince(start), $0.endDate?.timeIntervalSince(start)] })")
        try await reopened.close()
    }

    /// Several requests that left something are told in one alert, each reason once, and not
    /// again until Try Again.
    @MainActor @Test func severalProblemsAreToldInOneAlert() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let library = try Library(location: location)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("CREATE TRIGGER stop BEFORE DELETE ON fileToRemove BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        _ = try await recordApp(in: library)
        #expect(await library.deleteRecordings(ofApps: ["excluded"]).problem == .filesNotRemoved)
        _ = try await recordApp(in: library)
        #expect(await library.deleteAll().problem == .filesNotRemoved)
        let untold = try await library.untoldDeletionProblems()
        let problems = untold.flatMap(\.problems)
        #expect(problems == [.filesNotRemoved, .filesNotRemoved])
        let alert = SettingsCatalog.deletionAlert(for: problems, strings: .app)
        #expect(alert.messageText == "Some Recordings Couldn’t Be Deleted")
        #expect(alert.informativeText == "Some recording files couldn’t be removed.")
        #expect(alert.buttons.map(\.title) == ["OK", "Try Again"])
        try await library.markTold(untold)
        // Told once; the same problem in a later pass is not told again.
        _ = try await library.runDeletions()
        #expect(try await library.untoldDeletionProblems().isEmpty)
        try database.execute("DROP TRIGGER stop")
        try await library.retryDeletions()
        #expect(try await library.runDeletions().values.allSatisfy(\.isComplete))
        #expect(try database.query("SELECT COUNT(*) FROM deletion") { $0.integer(0) } == [0])
        try await library.close()
    }

    /// The log of writes is cut short before it is emptied after an app's deletion: the read
    /// error is told as space not given back, and not taken for a reader that holds the log. Another program's write
    /// first makes the library read the pages again.
    @Test func aReadErrorWhileTheLogIsEmptiedIsTold() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "RecordingsDeletion-\(UUID().uuidString)"))
        let log = URL(filePath: location.databaseURL.path + "-wal")
        let isCut = Mutex(false)
        let library = try Library(location: location, indexAfterDeletion: { _, _ in
            guard !isCut.withLock({ was in defer { was = true }; return was }) else { return }
            let other = try SQLiteDatabase(url: location.databaseURL)
            try other.execute("INSERT OR REPLACE INTO property (name, value) VALUES ('written', 'elsewhere')")
            let handle = try FileHandle(forWritingTo: log)
            try handle.truncate(atOffset: 4_096)
            try handle.close()
        })
        _ = try await recordApp(in: library)
        let deletion = await library.deleteRecordings(ofApps: ["excluded"])
        // The cut log leaves the library unreadable, so the note of the request fails too.
        #expect(deletion.problems == [.spaceNotReclaimed, .recordsNotDeleted] && deletion.deleted.frames == 1, "\(deletion)")
        try? await library.close()
    }
}
