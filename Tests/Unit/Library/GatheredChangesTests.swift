import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import App

/// What is being recorded waits in one transaction. Other work neither takes it along when it
/// fails, nor hides that it was lost.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct GatheredChangesTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    enum Work: CaseIterable { case age, all, app, marker, entries }

    private func makeLibrary(commitInterval: Duration? = nil, retryInterval: Duration = .zero) async throws -> (Library, SQLiteDatabase) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "GatheredChanges-\(UUID().uuidString)"))
        let library = try Library(location: location, commitInterval: commitInterval, retryInterval: retryInterval)
        let database = try SQLiteDatabase.beside(library)
        // A row of this table can be written, and then the transaction cannot be committed.
        try database.execute("CREATE TABLE uncommittable (chunkID INTEGER REFERENCES chunk(id) DEFERRABLE INITIALLY DEFERRED)")
        return (library, database)
    }

    private func count(_ table: String, in database: SQLiteDatabase) throws -> Int64 {
        try database.query("SELECT COUNT(*) FROM \(table)") { $0.integer(0) }.first ?? 0
    }

    /// The work fails at its commit, or ends the whole transaction before it.
    @Test(arguments: Work.allCases, ["INSERT INTO uncommittable VALUES (-1)", "SELECT RAISE(ROLLBACK, 'stopped')"])
    func workThatFailsUndoesOnlyItself(_ work: Work, by failure: String) async throws {
        let (library, database) = try await makeLibrary()
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: start, endDate: start.addingTimeInterval(60), resolution: 0,
            value: StateReading.encoded(NowPlayingValue(bundleID: "excluded", title: "Song")), source: "Tests"
        ))
        // The first thing that an app's deletion changes is its sound.
        let sound = try await library.beginSound(.application("excluded"), at: start)
        try await library.endSound(id: sound.id, at: start.addingTimeInterval(60), byteCount: 1)
        let date = start.addingTimeInterval(600)
        try await library.insert(ChunkRecord(id: 1, relativePath: "one.mov", displayID: 1, width: 10, height: 10, startDate: date))
        try await library.commit()
        for change in ["DELETE ON sound", "DELETE ON span", "INSERT ON marker", "DELETE ON property"] {
            try database.execute("CREATE TRIGGER \"\(change)\" AFTER \(change) BEGIN \(failure); END")
        }
        try database.execute("INSERT OR REPLACE INTO property (name, value) VALUES ('entryVectorsLeft', 'token')")

        let commit = try await library.insert(FrameRecord(id: 1, date: date, chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.insert(EventRecord(kind: "test", deviceID: device, date: date, identifier: nil, value: "{}", source: "Tests"))
        #expect(commit.outcome == .gathering)
        switch work {
        case .age: #expect(await library.purge(before: start.addingTimeInterval(120)).problem == .recordsNotDeleted)
        case .all: #expect(await library.deleteAll().problem == .notDeleted)
        case .app:
            let deletion = await library.deleteRecordings(ofApps: ["excluded"])
            #expect(deletion.problem == .recordsNotDeleted && deletion.deleted == .zero)
        case .marker: await #expect(throws: SQLiteError.self) { try await library.addMarker(at: date) }
        case .entries: await #expect(throws: SQLiteError.self) { try await library.finishedEntryRemoval("token") }
        }
        #expect(commit.outcome == .committed)
        #expect(try count("frame", in: database) == 1)
        #expect(try count("event", in: database) == 1)
        #expect(try count("span", in: database) == 1)
        #expect(try count("marker", in: database) == 0)
        try await library.close()
    }

    enum Loss: CaseIterable { case ownCommit, forcedCommit, otherWork, otherChange, read }

    private struct Recorder {
        let pipeline: CapturePipeline
        let indexer: TextIndexer
        let work: OrderedTasks
        let reported = Reported()

        func stop() async {
            await pipeline.seal()
            await indexer.drain()
        }
    }

    private func makeRecorder(for library: Library, clock: TestClock = TestClock()) async throws -> Recorder {
        let reader = TestReader()
        // The reading of the first frame would commit what is gathered.
        try await library.prepareText(for: reader.provenance)
        let indexer = TextIndexer(library: library, clock: clock, reader: reader)
        let work = OrderedTasks(priority: .utility)
        let pipeline = CapturePipeline(
            library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: clock, work: work
        ) { _, _ in Task { .observed(nil) } }
        let recorder = Recorder(pipeline: pipeline, indexer: indexer, work: work)
        pipeline.observeStorage { [weak pipeline, reported = recorder.reported] in
            if let pipeline { reported.states.withLock { $0.append(pipeline.storage) } }
        }
        return recorder
    }

    private final class Reported: Sendable {
        let states = Mutex<[CapturePipeline.Storage]>([])
        var all: [CapturePipeline.Storage] { states.withLock { $0 } }
    }

    private func sample(_ text: String, after seconds: TimeInterval, of displayID: CGDirectDisplayID = 1) -> CaptureSample {
        CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: [text]), displayID: displayID, date: start.addingTimeInterval(seconds))
    }

    /// Submits a sample and returns once its row is in the transaction under way. A library
    /// that commits by itself can have ended that meanwhile.
    private func gather(
        _ sample: CaptureSample, as frame: Int64, by recorder: Recorder, in library: Library, seenFrom database: SQLiteDatabase, commitsItself: Bool = false
    ) async throws {
        recorder.pipeline.submit(sample)
        try await wait(until: "the frame is stored") {
            if commitsItself, sample.outcome.didFail { return true }
            return (try? await library.identifierSeeds())?.frame == frame
        }
        guard !commitsItself else { return }
        #expect(try database.query("SELECT 1 FROM frame WHERE id = ?", [frame]) { $0.integer(0) }.isEmpty, "The frame is not committed.")
    }

    /// Has the library read a page that another connection wrote to the log, with the log's
    /// content gone. SQLite then undoes the transaction under way by itself.
    private func failToRead(in library: Library) async throws {
        let log = URL(filePath: library.location.databaseURL.path + "-wal")
        let content = try Data(contentsOf: log)
        let file = try FileHandle(forUpdating: log)
        try file.truncate(atOffset: 0)
        await #expect(throws: SQLiteError.self) { try await library.markerDates(from: .distantPast, to: .distantFuture) }
        try file.seek(toOffset: 0)
        try file.write(contentsOf: content)
        try file.close()
    }

    /// The recorder is told that stored frames were lost, at once and whoever made it happen.
    /// Nobody else is refused a change for it. A later frame that is stored says nothing
    /// until it is committed.
    @Test(arguments: Loss.allCases) func theRecorderIsToldOfLostFrames(_ loss: Loss) async throws {
        let (library, database) = try await makeLibrary(commitInterval: loss == .ownCommit ? .seconds(5) : nil)
        let commitsItself = loss == .ownCommit
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let recorder = try await makeRecorder(for: library)
        let reported = recorder.reported
        try await library.commit()
        try database.execute("INSERT INTO marker (date) VALUES (0)")
        try database.execute("CREATE TRIGGER refuse AFTER INSERT ON frame BEGIN INSERT INTO uncommittable VALUES (-1); END")
        try database.execute("CREATE TRIGGER stop BEFORE INSERT ON event BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")
        let lost = sample("One", after: 0)
        try await gather(lost, as: 1, by: recorder, in: library, seenFrom: database, commitsItself: commitsItself)
        #expect(commitsItself || reported.all.isEmpty)
        switch loss {
        case .ownCommit: break
        case .forcedCommit: await #expect(throws: SQLiteError.self) { try await library.entryMarks() }
        case .otherWork: #expect(await library.purge(before: start.addingTimeInterval(-60)).problem == .recordsNotDeleted)
        case .otherChange:
            await #expect(throws: SQLiteError.self) {
                try await library.insert(EventRecord(kind: "test", deviceID: device, date: start, identifier: nil, value: "{}", source: "Tests"))
            }
        case .read: try await failToRead(in: library)
        }
        try await wait(until: "the recorder is told") { reported.all == [.notStoring(nil)] }
        #expect(lost.outcome.didFail)
        #expect(try count("frame", in: database) == 0)

        // The disk is still full: the next frame is stored and lost too, and nothing says otherwise.
        let next = sample("Two", after: 2)
        try await gather(next, as: 2, by: recorder, in: library, seenFrom: database, commitsItself: commitsItself)
        _ = try? await library.commit()
        try await wait(until: "the loss is told") { next.outcome.didFail }
        await recorder.work.add {}.value
        #expect(reported.all == [.notStoring(nil)])

        // Another connection writes only while the library has no transaction.
        await recorder.indexer.drain()
        try await library.commit()
        try database.execute("DROP TRIGGER refuse; DROP TRIGGER stop")
        try await library.addMarker(at: start)
        let last = sample("Three", after: 4)
        try await gather(last, as: 3, by: recorder, in: library, seenFrom: database, commitsItself: commitsItself)
        #expect(commitsItself || reported.all == [.notStoring(nil)])
        try await library.commit()
        try await wait(until: "the recorder is told that frames are saved") { reported.all == [.notStoring(nil), .storing] }
        #expect(!last.outcome.didFail)
        #expect(try count("frame", in: database) == 1)
        await recorder.stop()
        try await library.close()
    }

    /// A frame captured before the loss can be stored after it. That it is saved does not show
    /// that what is captured now is, so the image is taken again and says it.
    @Test func aFrameCapturedBeforeALossDoesNotEndTheWarning() async throws {
        let (library, database) = try await makeLibrary()
        let recorder = try await makeRecorder(for: library)
        try await library.commit()
        try database.execute("CREATE TRIGGER stop BEFORE INSERT ON event BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")
        try await gather(sample("One", after: 0), as: 1, by: recorder, in: library, seenFrom: database)
        let (held, release) = AsyncStream<Void>.makeStream()
        recorder.work.add { for await _ in held {} }
        let earlier = sample("Two", after: 2)
        recorder.pipeline.submit(earlier)
        await #expect(throws: SQLiteError.self) {
            try await library.insert(EventRecord(kind: "test", deviceID: 1, date: start, identifier: nil, value: "{}", source: "Tests"))
        }
        release.finish()
        await recorder.work.add {}.value
        #expect(recorder.reported.all == [.notStoring(nil)])
        try await library.commit()
        #expect(try count("frame", in: database) == 1)
        #expect(recorder.reported.all == [.notStoring(nil)])
        #expect(earlier.outcome.didFail)
        let later = sample("Three", after: 4)
        try await gather(later, as: 3, by: recorder, in: library, seenFrom: database)
        #expect(recorder.reported.all == [.notStoring(nil)])
        try await library.commit()
        #expect(recorder.reported.all == [.notStoring(nil), .storing])
        #expect(!later.outcome.didFail)
        await recorder.stop()
        try await library.close()
    }

    /// The commit before a seal can lose the frames, and the seal can then succeed. Nobody is
    /// told in between that frames are saved.
    @Test func aSealAfterALossDoesNotEndTheWarning() async throws {
        let (library, database) = try await makeLibrary()
        let recorder = try await makeRecorder(for: library)
        try await library.commit()
        try database.execute("CREATE TRIGGER refuse AFTER INSERT ON frame BEGIN INSERT INTO uncommittable VALUES (-1); END")
        let lost = sample("One", after: 0)
        try await gather(lost, as: 1, by: recorder, in: library, seenFrom: database)
        await recorder.pipeline.seal()
        #expect(try library.unsealedChunks().isEmpty)
        #expect(recorder.reported.all == [.notStoring(nil)])
        #expect(lost.outcome.didFail)
        await recorder.stop()
        try await library.close()
    }

    /// A finished movie whose row cannot say so shows none of its frames. It is tried again
    /// by itself, and nobody is told that all is well before that.
    @Test(arguments: [false, true]) func aChunkThatCouldNotBeSealedIsSealedLater(onItsTurn: Bool) async throws {
        let (library, database) = try await makeLibrary()
        let recorder = try await makeRecorder(for: library)
        try await library.commit()
        try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF isSealed ON chunk BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")
        try await gather(sample("One", after: 0), as: 1, by: recorder, in: library, seenFrom: database)
        await recorder.pipeline.seal()
        #expect(recorder.reported.all == [.notStoring(nil)])
        #expect(try count("frame", in: database) == 1)
        #expect(try library.unsealedChunks().count == 1)
        #expect(recorder.pipeline.unreadableFrom == start)
        // A later frame that is saved does not make the first one readable.
        try await gather(sample("Two", after: 2), as: 2, by: recorder, in: library, seenFrom: database)
        try await library.commit()
        #expect(recorder.reported.all == [.notStoring(nil)])

        // Another connection writes only while the library has no transaction.
        await recorder.indexer.drain()
        try await library.commit()
        try database.execute("DROP TRIGGER stop")
        if onItsTurn {
            try await #require(recorder.pipeline.sealOverdue()).value
        } else {
            await recorder.pipeline.seal(through: start)
        }
        #expect(try library.unsealedChunks().map(\.id) == [2])
        #expect(recorder.reported.all == [.notStoring(nil), .storing])
        await recorder.stop()
        #expect(try library.unsealedChunks().isEmpty)
        try await library.close()
    }

    /// However many wait for the frames of finished movies, what failed is not tried again at once.
    @Test func thoseWhoWaitDoNotRepeatAFailedSeal() async throws {
        let (library, database) = try await makeLibrary(retryInterval: .seconds(3600))
        let recorder = try await makeRecorder(for: library)
        try await library.commit()
        try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF isSealed ON chunk BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")
        try await gather(sample("One", after: 0), as: 1, by: recorder, in: library, seenFrom: database)
        await recorder.pipeline.seal()
        await recorder.indexer.drain()
        try await library.commit()
        // It could be sealed now, but nothing is tried before its time.
        try database.execute("DROP TRIGGER stop")
        for _ in 0..<3 { await recorder.pipeline.seal() }
        #expect(recorder.pipeline.sealOverdue() == nil)
        #expect(try library.unsealedChunks().count == 1)
        await recorder.stop()
        try await library.close()
    }

    /// A movie left by an earlier run that cannot be sealed at launch is sealed in this one.
    @Test func aChunkThatCouldNotBeSealedAtLaunchIsSealedLater() async throws {
        let (earlier, database) = try await makeLibrary()
        let first = try await makeRecorder(for: earlier)
        try await earlier.commit()
        try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF isSealed ON chunk BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")
        try await gather(sample("One", after: 0), as: 1, by: first, in: earlier, seenFrom: database)
        await first.stop()
        try await earlier.close()

        let library = try Library(location: earlier.location, commitInterval: nil, retryInterval: .zero)
        await library.sealFinishedChunks()
        let recorder = try await makeRecorder(for: library)
        #expect(recorder.pipeline.unreadableFrom == start)
        #expect(recorder.pipeline.storage == .notStoring(nil))
        try await library.commit()
        try database.execute("DROP TRIGGER stop")
        await recorder.pipeline.seal(through: start)
        #expect(try library.unsealedChunks().isEmpty)
        #expect(try await library.frame(at: start)?.id == 1)
        #expect(recorder.pipeline.storage == .storing)
        await recorder.stop()
        try await library.close()
    }

    /// A movie that cannot be read now may be whole. Nothing of it is removed, and it is read
    /// again at the next attempt.
    @Test func aMovieThatCannotBeMeasuredKeepsItsFrames() async throws {
        let (earlier, database) = try await makeLibrary()
        let first = try await makeRecorder(for: earlier)
        try await earlier.commit()
        try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF isSealed ON chunk BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")
        try await gather(sample("One", after: 0), as: 1, by: first, in: earlier, seenFrom: database)
        await first.stop()
        try await earlier.close()
        try database.execute("DROP TRIGGER stop")
        let path = try #require(try database.query("SELECT relativePath FROM chunk") { $0.text(0) }.first)
        let movie = earlier.location.chunkURL(relativePath: path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: movie.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: movie.path) }

        let library = try Library(location: earlier.location, commitInterval: nil, retryInterval: .zero)
        await library.sealFinishedChunks()
        #expect(try count("frame", in: database) == 1)
        #expect(try library.unsealedChunks().count == 1)
        #expect(FileManager.default.fileExists(atPath: movie.path))
        let storage = FrameStorage(library: library)
        // It is from an earlier run: what is recorded now is saved.
        #expect(storage.state == .storing)
        // It can be read again, and now its row cannot be written.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: movie.path)
        try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF isSealed ON chunk BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")
        await library.sealFinishedChunks()
        #expect(storage.state == .notStoring(nil))
        try database.execute("DROP TRIGGER stop")
        await library.sealFinishedChunks()
        #expect(storage.state == .storing)
        #expect(try library.unsealedChunks().isEmpty)
        #expect(try await library.frame(at: start)?.id == 1)
        try await library.close()
    }

    /// The app can stop, or a change be undone, after a movie took a picture and before the
    /// picture's row was committed. The movie is sealed without such pictures, and each row
    /// that is left names its own.
    @Test(arguments: [false, true]) func aMovieIsSealedWithThePicturesThatRowsName(cannotBeWritten: Bool) async throws {
        let (library, database) = try await makeLibrary()
        let first = chunk(1), path = library.location.chunkURL(relativePath: first.relativePath)
        let writer = try await ChunkWriter(url: path, width: 320, height: 192)
        for index in 0..<6 { _ = try await writer.append(TestImages.grey(40 + index * 30, width: 320, height: 192)) }
        let byteCount = try await writer.finish()
        let written = try await TestImages.greys(ofChunkAt: path, count: 6)
        try await library.insert(ChunkRecord(id: 1, relativePath: first.relativePath, displayID: 1, width: 320, height: 192, startDate: start))
        // Pictures 1, 4 and 5 have no row, and the row for 9 has no picture.
        for (id, index) in [(1, 0), (2, 2), (3, 3), (4, 9)] as [(Int64, Int)] {
            try await library.insert(FrameRecord(id: id, date: start.addingTimeInterval(Double(index)), chunkID: 1, chunkIndex: index, windowSpanID: nil))
        }
        try await library.commit()
        let folder = path.deletingLastPathComponent()
        if cannotBeWritten { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path) }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        await library.finish(first, holding: (6, byteCount))
        if cannotBeWritten {
            // The folder is at fault, so the movie is not set aside, however often it is tried.
            for _ in 0..<4 { await library.sealFinishedChunks() }
            #expect(try library.unsealedChunks().count == 1)
            #expect(try count("frame", in: database) == 4)
            #expect(FrameStorage(library: library).state == .notStoring(.notPermitted))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            await library.sealFinishedChunks()
        }
        #expect(try library.unsealedChunks().isEmpty)
        #expect(FrameStorage(library: library).state == .storing)
        let rows = try database.query("SELECT id, chunkIndex FROM frame ORDER BY id") { [$0.integer(0), $0.integer(1)] }
        #expect(rows == [[1, 0], [2, 1], [3, 2]])
        let (relativePath, frameCount, bytes) = try #require(try database.query("SELECT relativePath, frameCount, byteCount FROM chunk") {
            ($0.text(0), $0.integer(1), $0.integer(2))
        }.first)
        let movie = library.location.chunkURL(relativePath: relativePath)
        let measured = try await ChunkRecovery.measure(movie)
        #expect(measured.frameCount == 3 && frameCount == 3 && measured.byteCount == bytes)
        // The old movie is gone, and the pictures are those the rows had. Encoded once more, a
        // picture decodes to nearly the same pixels.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [movie.lastPathComponent])
        let greys = try await TestImages.greys(ofChunkAt: movie, count: 3)
        #expect(greys.count == 3 && zip(greys, [written[0], written[2], written[3]]).allSatisfy { abs($0 - $1) <= 2 }, "\(greys) of \(written)")
        try await library.close()
    }

    /// None of a movie's pictures has a row: the movie goes.
    @Test func aMovieWhosePicturesHaveNoRowGoes() async throws {
        let (library, database) = try await makeLibrary()
        let path = library.location.chunkURL(relativePath: chunk(1).relativePath)
        let writer = try await ChunkWriter(url: path, width: 400, height: 300)
        _ = try await writer.append(TestImages.pixelBuffer(lines: ["One"], width: 400, height: 300))
        let byteCount = try await writer.finish()
        try await library.insert(chunk(1))
        await library.finish(chunk(1), holding: (1, byteCount))
        #expect(try count("chunk", in: database) == 0)
        #expect(!FileManager.default.fileExists(atPath: path.path))
        try await library.close()
    }

    /// A movie that can never be read is set aside: it ends no movie being written and warns
    /// of nothing, and the next launch tries it again.
    @Test func aMovieThatCannotBeReadIsSetAside() async throws {
        let (library, database) = try await makeLibrary()
        let recorder = try await makeRecorder(for: library)
        try await library.insert(chunk(1))
        try await library.insert(FrameRecord(id: 1, date: chunk(1).startDate, chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.commit()
        let movie = library.location.chunkURL(relativePath: chunk(1).relativePath)
        try FileManager.default.createDirectory(at: movie.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A box whose length cannot be.
        try Data([0, 0, 0, 3] + Array("moov".utf8) + [UInt8](repeating: 0, count: 16)).write(to: movie)

        await library.finish(chunk(1), holding: nil)
        await library.sealFinishedChunks()
        #expect(recorder.pipeline.storage != .storing)
        #expect(recorder.pipeline.unreadableFrom == chunk(1).startDate)
        #expect(try await library.textProgress() == (0, 1))
        await library.sealFinishedChunks()
        #expect(recorder.pipeline.storage == .storing)
        #expect(recorder.pipeline.unreadableFrom == .distantFuture)
        #expect(!library.waitingChunks.withLock { $0.canBeTried })
        #expect(try await library.textProgress() == (0, 0))
        #expect(try await library.pictureProgress() == (0, 0))
        #expect(try count("frame", in: database) == 1)
        #expect(FileManager.default.fileExists(atPath: movie.path))

        // A movie is being written, and a moment between the two is opened.
        let next = CapturePipeline(
            library: library, indexer: recorder.indexer, seeds: try await library.identifierSeeds(), clock: TestClock(), work: recorder.work
        ) { _, _ in Task { .observed(nil) } }
        let later = Recorder(pipeline: next, indexer: recorder.indexer, work: recorder.work)
        try await gather(sample("Two", after: 60), as: 2, by: later, in: library, seenFrom: database)
        #expect(next.unreadableFrom == start.addingTimeInterval(60))
        await next.seal(through: start.addingTimeInterval(30))
        #expect(next.unreadableFrom == start.addingTimeInterval(60))
        await later.stop()
        #expect(try library.unsealedChunks().map(\.id) == [1])
        try await library.close()

        let launched = try Library(location: library.location, commitInterval: nil, retryInterval: .zero)
        #expect(launched.waitingChunks.withLock { Array($0.chunks.keys) } == [1])
        for _ in 1...3 {
            await launched.sealFinishedChunks()
            #expect(FrameStorage(library: launched).state == .storing)
        }
        #expect(launched.waitingChunks.withLock { $0.setAside } == [1])
        // It goes with the old recordings, as if it could be read.
        _ = await launched.purge(before: start.addingTimeInterval(30))
        #expect(try database.query("SELECT id FROM chunk") { $0.integer(0) } == [2])
        #expect(!FileManager.default.fileExists(atPath: movie.path))
        try await launched.close()
    }

    /// Three attempts and six pauses are the least before a movie is set aside. An error of the
    /// disk counts only when the library saved something since the attempt before.
    @Test func onlyWhatIsTheMoviesOwnFaultCounts() {
        let began = ContinuousClock.now, pause = Duration.seconds(10)
        func attempts(_ error: any Error, saving: Bool, every interval: Duration) -> Int? {
            var waiting = WaitingChunks.Chunk(startDate: start, relativePath: "1.mov")
            return (0..<20).first { attempt in
                let now = began + interval * attempt
                return waiting.couldNotBeMeasured(error, at: now, lastSaved: saving ? now - .seconds(1) : nil, pause: pause)
            }
        }
        #expect(attempts(ChunkRecovery.Failure.unknownLength, saving: false, every: .seconds(10)) == 6)
        #expect(attempts(ChunkRecovery.Failure.unknownLength, saving: false, every: .seconds(100)) == 2)
        let disk = CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(.EIO)])
        #expect(attempts(disk, saving: false, every: .seconds(10)) == nil)
        #expect(attempts(disk, saving: true, every: .seconds(10)) == 7)
    }

    private func chunk(_ id: Int64) -> ChunkRecord {
        ChunkRecord(id: id, relativePath: "\(id).mov", displayID: 1, width: 10, height: 10, startDate: start.addingTimeInterval(Double(id)))
    }

    /// One movie that can never be sealed holds up none of the others. Only what stops every
    /// change ends an attempt.
    @Test(arguments: [false, true]) func aMovieThatCannotBeSealedHoldsUpNoOther(isEveryChangeStopped: Bool) async throws {
        let (library, database) = try await makeLibrary(retryInterval: .seconds(3600))
        for id: Int64 in 1...3 {
            try await library.insert(chunk(id))
            try await library.insert(FrameRecord(id: id, date: chunk(id).startDate, chunkID: id, chunkIndex: 0, windowSpanID: nil))
        }
        try await library.commit()
        if isEveryChangeStopped {
            try database.execute("BEGIN IMMEDIATE")
            for id: Int64 in 1...3 { await library.finish(chunk(id), holding: (1, 10)) }
            // Each was tried when it was finished, and nothing is tried again before its time.
            try database.execute("COMMIT")
            #expect(library.waitingChunks.withLock { $0.chunks.count } == 3)
        } else {
            try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF isSealed ON chunk WHEN NEW.id = 1 BEGIN SELECT RAISE(ABORT, 'stopped'); END")
            for id: Int64 in 1...3 { await library.finish(chunk(id), holding: (1, 10)) }
            #expect(try library.unsealedChunks().map(\.id) == [1])
            #expect(library.waitingChunks.withLock { $0.earliest } == chunk(1).startDate)
        }
        await library.sealFinishedChunks()
        #expect(try library.unsealedChunks().count == (isEveryChangeStopped ? 3 : 1))
        try await library.close()

        // At the next launch those of the earlier run are all tried.
        let next = try Library(location: library.location, commitInterval: nil, retryInterval: .seconds(3600))
        for id: Int64 in 1...3 { next.waitingChunks.withLock { $0.chunks[id]?.content = (1, 10) } }
        if isEveryChangeStopped { try database.execute("BEGIN IMMEDIATE") }
        await next.sealFinishedChunks()
        if isEveryChangeStopped {
            try database.execute("COMMIT")
            // The first showed that nothing can be changed.
            #expect(next.waitingChunks.withLock { $0.chunks.values.map(\.failureCount).sorted() } == [0, 0, 1])
        } else {
            #expect(try next.unsealedChunks().map(\.id) == [1])
        }
        try await next.close()
    }

    /// What the writer of a movie said is true at the next attempt too. Nothing else is asked.
    @Test func aMovieIsNotMeasuredWhenItsWriterSaidWhatItHolds() async throws {
        let (library, database) = try await makeLibrary()
        try await library.insert(chunk(1))
        for id: Int64 in 1...3 {
            try await library.insert(FrameRecord(id: id, date: start.addingTimeInterval(Double(id)), chunkID: 1, chunkIndex: Int(id - 1), windowSpanID: nil))
        }
        try await library.commit()
        try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF isSealed ON chunk BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        await library.finish(chunk(1), holding: (3, 10))
        #expect(try library.unsealedChunks().count == 1)
        try database.execute("DROP TRIGGER stop")
        // There is no file: measured, the movie would hold nothing.
        await library.sealFinishedChunks()
        #expect(try library.unsealedChunks().isEmpty)
        #expect(try count("frame", in: database) == 3)
        try await library.close()
    }

    @Test func deletingAllLeavesNoMovieWaiting() async throws {
        let (library, database) = try await makeLibrary()
        try await library.insert(chunk(1))
        // Each picture has its row, so that only the trigger stops the seal.
        for id: Int64 in 1...3 {
            try await library.insert(FrameRecord(id: id, date: start.addingTimeInterval(Double(id)), chunkID: 1, chunkIndex: Int(id - 1), windowSpanID: nil))
        }
        try await library.commit()
        try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF isSealed ON chunk BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        await library.finish(chunk(1), holding: (3, 10))
        let storage = FrameStorage(library: library)
        #expect(storage.state == .notStoring(nil))
        #expect(await library.deleteAll().problem != .notDeleted)
        #expect(storage.state == .storing)
        #expect(library.waitingChunks.withLock { $0.earliest } == .distantFuture)
        try await library.close()
    }

    /// The display whose frames are lost can be gone. Then an image of another one, which need
    /// not have changed, shows that images are saved again.
    @Test func aLossHasTheImageOfEveryDisplayTakenAgain() async throws {
        let (library, database) = try await makeLibrary()
        let recorder = try await makeRecorder(for: library)
        try await library.commit()
        let remaining = sample("One", after: 0)
        try await gather(remaining, as: 1, by: recorder, in: library, seenFrom: database)
        try await library.commit()
        try database.execute("CREATE TRIGGER stop BEFORE INSERT ON event BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")
        let gone = sample("Two", after: 2, of: 2)
        try await gather(gone, as: 2, by: recorder, in: library, seenFrom: database)
        #expect(!remaining.outcome.didFail)
        await #expect(throws: SQLiteError.self) {
            try await library.insert(EventRecord(kind: "test", deviceID: 1, date: start, identifier: nil, value: "{}", source: "Tests"))
        }
        #expect(gone.outcome.didFail)
        #expect(remaining.outcome.didFail)
        await recorder.pipeline.sealChunks(except: [1])
        #expect(recorder.reported.all == [.notStoring(nil)])
        let again = sample("One", after: 4)
        try await gather(again, as: 3, by: recorder, in: library, seenFrom: database)
        try await library.commit()
        #expect(recorder.reported.all == [.notStoring(nil), .storing])
        await recorder.stop()
        try await library.close()
    }

    /// Changes of the activity log that were lost once are committed by the call that writes
    /// them again, so nothing can come between the two.
    @Test func changesWrittenAgainAreCommittedByTheSameCall() async throws {
        let (library, database) = try await makeLibrary()
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let span = SpanRecord(kind: "test", deviceID: device, startDate: start, endDate: nil, resolution: 0, value: "{}", source: "Tests")
        let reading = StateReading(kind: "test", value: "{}")
        let transition = ActivityRecorder.Transition(starts: [(reading, span, false)])
        let result = try await library.recordActivity(transition, deviceID: device, open: [:], after: nil, wasLost: true)
        #expect(result.commit == nil)
        #expect(try database.query("SELECT id FROM span") { $0.integer(0) } == [result.ids[reading]])
        try await library.close()
    }

    /// The importer goes on from the devices and the states it finds, and moves its place in
    /// the imported files. A pass that finds nothing new commits nothing of what is gathered.
    @Test func whatTheImporterGoesOnFromIsCommitted() async throws {
        let (library, database) = try await makeLibrary()
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let revision = library.importRevision.current
        func peer(_ identifier: String, messaging: String?) -> BiomeStore.Peer {
            BiomeStore.Peer(identifier: identifier, isThisDevice: false, messagingIdentifier: messaging, platform: "iPhone", systemBuild: "1", lastSyncDate: start)
        }
        func aliases() throws -> [Int64] { try database.query("SELECT deviceID FROM deviceAlias ORDER BY syncIdentifier") { $0.integer(0) } }
        try await library.noteSyncPeers([peer("a", messaging: nil), peer("b", messaging: nil)], thisDeviceID: device, revision: revision)
        let apart = try aliases()
        #expect(Set(apart).count == 2)
        let state = try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: apart[0], startDate: start, endDate: nil, resolution: 0,
            value: StateReading.encoded(NowPlayingValue(bundleID: "player", title: "Song")), source: "Biome.Test"
        ))
        // Both are known, and turn out to be one device.
        let merged = [peer("a", messaging: "one"), peer("b", messaging: "one")]
        try await library.noteSyncPeers(merged, thisDeviceID: device, revision: revision)
        #expect(Set(try aliases()).count == 1)
        #expect(try database.query("SELECT deviceID FROM span WHERE id = ?", [state]) { $0.integer(0) } == [try #require(aliases().first)])

        let pause = DateInterval(start: start.addingTimeInterval(10), duration: 10)
        try await library.prepareImportedStates(
            deviceID: device, pauses: RecordingPauses(ended: [pause]), boundaries: ImportBoundaries(observedAt: start), revision: revision
        )
        #expect(try database.query("SELECT COUNT(*) FROM span WHERE endDate IS NULL AND startDate < ?", [pause.end]) { $0.integer(0) } == [0])

        try await library.insert(chunk(1))
        let commit = try await library.insert(FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.noteSyncPeers(merged, thisDeviceID: device, revision: revision)
        try await library.prepareImportedStates(
            deviceID: device, pauses: RecordingPauses(ended: [pause]), boundaries: ImportBoundaries(observedAt: start), revision: revision
        )
        #expect(commit.outcome == .gathering)
        try await library.close()
    }

    /// What a caller keeps in memory or goes on from is committed when the call returns.
    @Test func aDeviceIsSavedBeforeItsNumberIsUsed() async throws {
        let (library, database) = try await makeLibrary()
        let id = try await library.deviceID(identifier: "other", model: "Test")
        #expect(try database.query("SELECT id FROM device WHERE identifier = 'other'") { $0.integer(0) } == [id])
        try await library.close()
    }

    /// Capture can begin again while nothing can be saved, and the failure is not told again.
    @Test @MainActor func capturingAgainDoesNotHideThatNothingIsSaved() async throws {
        let clock = TestClock()
        var system = SystemSources.test(clock: clock)
        system.screen.displays = { _ in [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) { try ScreenImage(TestImages.screenImage()) }] }
        let (library, database) = try await makeLibrary()
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "GatheredChangesTests-\(UUID().uuidString)")))
        preferences.captureInterval = 3600
        let permissions = await PermissionMonitor(system: system.permissions, workspace: system.announcements.workspace, clock: clock)
        let controller = CaptureController(
            library: library, seeds: try await library.identifierSeeds(), preferences: preferences, permissions: permissions,
            screen: system.screen, announcements: system.announcements, clock: clock, textReader: TestReader(),
            stateBox: CaptureStateBox(), counterparts: { _ in [] }, onStateChange: {}, frontWindow: { _, _ in Task { .observed(nil) } }
        )
        try database.execute("CREATE TRIGGER refuse BEFORE INSERT ON chunk BEGIN SELECT RAISE(ABORT, 'refused'); END")
        await controller.restart(after: .zero).value
        try await wait(until: "the failure shows") { controller.state == .couldNotSave(nil) }
        await controller.restart(after: .zero).value
        #expect(controller.state == .couldNotSave(nil))

        try database.execute("DROP TRIGGER refuse")
        await controller.restart(after: .zero).value
        await controller.sealForViewing()
        try await wait(until: "a frame is saved") { controller.state == .capturing }
        await controller.shutDown()
        try await library.close()
    }
}
