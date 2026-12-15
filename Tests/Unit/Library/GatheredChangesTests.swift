import Foundation
import Synchronization
import Testing
@testable import App

/// What is being recorded waits in one transaction. Other work neither takes it along when it
/// fails, nor hides that it was lost.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct GatheredChangesTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    enum Work: CaseIterable { case age, all, app, marker, entries }

    private func makeLibrary(commitInterval: Duration? = nil, sealRetryInterval: Duration = .zero) async throws -> (Library, SQLiteDatabase) {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "GatheredChanges-\(UUID().uuidString)"))
        let library = try Library(location: location, commitInterval: commitInterval, sealRetryInterval: sealRetryInterval)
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
        case .age: #expect(await library.purge(before: start.addingTimeInterval(120)).commit == .none)
        case .all: #expect(await library.deleteAll().commit == .none)
        case .app: #expect(await library.deleteRecordings(ofApps: ["excluded"]).commit == .none)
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
        ) { _ in Task { .observed(nil) } }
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

    private func sample(_ text: String, after seconds: TimeInterval) -> CaptureSample {
        CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: [text]), displayID: 1, date: start.addingTimeInterval(seconds))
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
        case .otherWork: #expect(await library.purge(before: start.addingTimeInterval(-60)).commit == .none)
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
        #expect(try await library.unsealedChunks().isEmpty)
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
        #expect(try await library.unsealedChunks().count == 1)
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
        #expect(try await library.unsealedChunks().map(\.id) == [2])
        #expect(recorder.reported.all == [.notStoring(nil), .storing])
        await recorder.stop()
        #expect(try await library.unsealedChunks().isEmpty)
        try await library.close()
    }

    /// However many wait for the frames of finished movies, what failed is not tried again at once.
    @Test func thoseWhoWaitDoNotRepeatAFailedSeal() async throws {
        let (library, database) = try await makeLibrary(sealRetryInterval: .seconds(3600))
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
        #expect(try await library.unsealedChunks().count == 1)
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

        let library = try Library(location: earlier.location, commitInterval: nil, sealRetryInterval: .zero)
        await library.sealFinishedChunks()
        let recorder = try await makeRecorder(for: library)
        #expect(recorder.pipeline.unreadableFrom == start)
        #expect(recorder.pipeline.storage == .notStoring(nil))
        try await library.commit()
        try database.execute("DROP TRIGGER stop")
        await recorder.pipeline.seal(through: start)
        #expect(try await library.unsealedChunks().isEmpty)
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

        let library = try Library(location: earlier.location, commitInterval: nil, sealRetryInterval: .zero)
        await library.sealFinishedChunks()
        #expect(try count("frame", in: database) == 1)
        #expect(try await library.unsealedChunks().count == 1)
        #expect(FileManager.default.fileExists(atPath: movie.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: movie.path)
        await library.sealFinishedChunks()
        #expect(try await library.unsealedChunks().isEmpty)
        #expect(try await library.frame(at: start)?.id == 1)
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
            stateBox: CaptureStateBox(), counterparts: { _ in [] }, onStateChange: {}, frontWindow: { _ in Task { .observed(nil) } }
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
