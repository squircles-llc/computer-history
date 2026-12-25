import Foundation
import Testing
@testable import App

/// The activity log's bookkeeping: readings into spans, and what is stored when the log
/// stops, resumes or is paused.
@Suite(.temporaryFolder) struct ActivityLogTests {
    private struct Value: Encodable {
        let name: String
    }

    /// A source whose state the test sets.
    private final class Source: StateSource, @unchecked Sendable {
        var kinds: Set<String> = ["test"]
        var readings: [StateReading] = []
        func read() async -> [StateReading] { readings }
    }

    /// A source of what the screen shows, which counts its reads.
    private final class ScreenSource: StateSource, @unchecked Sendable {
        let kinds: Set<String> = ["window"]
        let readsScreen = true
        var readings: [StateReading] = []
        private(set) var readCount = 0
        func read() async -> [StateReading] {
            readCount += 1
            return readings
        }
    }

    /// A source that holds the recorder's command that applies the excluded apps until the
    /// test releases it.
    private final class HeldSource: StateSource, @unchecked Sendable {
        let kinds: Set<String> = ["test"]
        let release = DispatchSemaphore(value: 0)
        /// Called by the recorder while it applies a change of the excluded apps.
        func setExcludedApps(_ apps: ExcludedApps) { release.wait() }
        func read() async -> [StateReading] { [] }
    }

    /// Whether the displays sleep, as the test sets it.
    private final class Displays: @unchecked Sendable {
        var areAsleep = false
    }

    private func makeLibrary() throws -> (library: Library, location: LibraryLocation) {
        let directory = TemporaryFolder.current.appending(path: "ActivityTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        return (try Library(location: location), location)
    }

    private let device = DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1")

    @Test func aChangedValueEndsOneSpanAndBeginsAnother() {
        var tracker = SpanTracker()
        let first = StateReading(kind: "power", value: Value(name: "Battery"))
        let second = StateReading(kind: "power", value: Value(name: "AC"))
        let other = StateReading(kind: "display", identifier: "A", value: Value(name: "Built-in"))

        #expect(tracker.update(to: [first, other], kinds: ["power", "display"]) == [.begin(other), .begin(first)])
        #expect(tracker.update(to: [first, other], kinds: ["power", "display"]).isEmpty)
        #expect(tracker.update(to: [second, other], kinds: ["power", "display"]) == [.end(first), .begin(second)])
        // Kinds that were not read are left as they are.
        #expect(tracker.update(to: [], kinds: ["power"]) == [.end(second)])
        #expect(tracker.open == [other])
    }

    @Test func anAppCannotBackdateAReadingAcrossItsExclusion() async throws {
        let (library, _) = try makeLibrary()
        let recorder = ActivityRecorder(
            library: library, sources: [], device: device, counterparts: { _ in [] }, clock: TestClock()
        ) { false }
        let source = Source()
        func at(_ second: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_000_000 + second) }
        recorder.configure(isPaused: false, excludedBundleIDs: ["app", "other"], at: at(0))
        recorder.start(at: at(0))
        source.readings = [
            StateReading(kind: "test", identifier: "padded", value: Value(name: "One"), began: at(2), bundleID: " App "),
            StateReading(kind: "test", identifier: "unnamed", value: Value(name: "Two"), began: at(2), bundleID: "\u{a0}"),
            StateReading(kind: "test", identifier: "device", value: Value(name: "Three"), began: at(2))
        ]
        _ = await recorder.read(source, at: at(4))
        recorder.configure(isPaused: false, excludedBundleIDs: ["other"], at: at(10))
        _ = await recorder.read(source, at: at(15))
        recorder.configure(isPaused: false, excludedBundleIDs: [], at: at(20))
        _ = await recorder.read(source, at: at(25))
        await recorder.stop(at: at(30))
        let spans = try await library.spans(from: at(0), to: at(30), kinds: ["test"])
        // A reading that names no app is of no excluded app.
        #expect(Dictionary(uniqueKeysWithValues: spans.map { ($0.identifier, $0.startDate) }) == ["device": at(2), "padded": at(10), "unnamed": at(2)])
    }

    @Test func aKnownOnsetEndsThePreviousPlayAndUnrelatedSourcesKeepTheirDates() async throws {
        let (library, _) = try makeLibrary()
        let recorder = ActivityRecorder(library: library, sources: [], device: device, clock: TestClock()) { false }
        let source = Source()
        source.kinds = [SpanRecord.nowPlayingKind, SpanRecord.unavailableKind]
        func at(_ second: TimeInterval) -> Date { Date(timeIntervalSince1970: second) }
        func play(_ title: String, at date: Date) -> StateReading {
            StateReading(
                kind: SpanRecord.nowPlayingKind, identifier: title,
                value: NowPlayingValue(bundleID: "com.example.music", title: title), began: date
            )
        }
        recorder.start(at: at(90))
        source.readings = [play("A", at: at(100))]
        _ = await recorder.read(source, at: at(100))
        source.readings.append(StateReading(kind: SpanRecord.unavailableKind, identifier: "first", began: at(108)))
        _ = await recorder.read(source, at: at(108))
        source.readings[0] = play("B", at: at(105))
        source.readings.append(StateReading(kind: SpanRecord.unavailableKind, identifier: "second", began: at(102)))
        _ = await recorder.read(source, at: at(110))
        let spans = try await library.spans(from: at(90), to: at(120))
        let plays = spans.filter { $0.kind == SpanRecord.nowPlayingKind }
        #expect(plays.map(\.startDate) == [at(100), at(105)])
        #expect(plays.map(\.endDate) == [at(105), nil])
        #expect(plays.map(\.resolution) == [0, 0])
        #expect(spans.first { $0.identifier == "second" }?.startDate == at(102))
        await recorder.stop(at: at(120))
    }

    @Test(.timeLimit(.minutes(1))) func theFirstObservationIsRetriedWithoutAnotherStart() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "ActivityTests-\(UUID().uuidString)"))
        let library = try Library(location: location, commitInterval: .zero)
        let source = Source()
        let recorder = ActivityRecorder(library: library, sources: [source], device: device, clock: TestClock()) { false }
        let database = try SQLiteDatabase.beside(library)
        try database.execute("""
            CREATE TRIGGER refuse BEFORE INSERT ON span WHEN NEW.kind = 'test'
            BEGIN SELECT RAISE(ABORT, 'stopped'); END
            """)
        source.readings = [StateReading(kind: "test", identifier: "first")]
        let start = Date(timeIntervalSince1970: 1_000_000)
        recorder.start(at: start)
        await recorder.drain()
        #expect(!recorder.status.isRunning)
        #expect(try await library.activityCheckpoint()?.date == start)
        try database.execute("DROP TRIGGER refuse")
        recorder.refresh()
        await recorder.drain()
        #expect(recorder.status.isRunning)
        let spans = try await library.spans(from: start, to: .distantFuture, kinds: ["test"])
        #expect(spans.map(\.startDate) == [start])
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aFailedLaunchRetainsTheRulesInForceUntilItsRetry() async throws {
        let (library, _) = try makeLibrary()
        let recorder = ActivityRecorder(library: library, sources: [], device: device, clock: TestClock()) { false }
        let database = try SQLiteDatabase.beside(library)
        try database.execute("""
            CREATE TRIGGER refuse BEFORE INSERT ON property WHEN NEW.name = 'activityCheckpoint'
            BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END
            """)
        let start = Date(timeIntervalSince1970: 1_000_000)
        let excluded = start.addingTimeInterval(5)
        let included = start.addingTimeInterval(10)
        recorder.start(at: start)
        recorder.configure(isPaused: true, excludedBundleIDs: ["com.example.app"], at: excluded)
        recorder.configure(isPaused: false, excludedBundleIDs: [], at: included)
        await recorder.drain()
        #expect(!recorder.status.isRunning)
        #expect(await !recorder.isReadyForImport)
        try database.execute("DROP TRIGGER refuse")
        recorder.refresh()
        await recorder.drain()
        #expect(recorder.status.isRunning)
        #expect(await recorder.isReadyForImport)
        let id = try await library.deviceID(identifier: device.identifier, model: device.model)
        let intervals = try await library.importBoundaries(deviceID: id, through: .distantFuture)
        let closed = DateInterval(start: excluded, end: included)
        #expect(intervals.exclusions(of: "com.example.app") == [closed])
        #expect(try await library.recordingPauses(deviceID: id).ended == [closed])
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func anUnrelatedRollbackReplaysEveryGatheredChangeInOrder() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        let library = try Library(location: location, commitInterval: nil)
        let recorderSource = Source()
        let recorder = ActivityRecorder(library: library, sources: [recorderSource], device: device, clock: TestClock()) { false }
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("""
            CREATE TRIGGER refuse BEFORE INSERT ON event WHEN NEW.kind = 'unrelated'
            BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END
            """)
        let id = try await library.deviceID(identifier: device.identifier, model: device.model)
        let start = Date(timeIntervalSince1970: 1_000_000)
        recorderSource.readings = [StateReading(kind: "test", identifier: "first")]
        recorder.start(at: start)
        await recorder.drain()
        let pages = await library.writtenPageCount()
        recorderSource.readings = [StateReading(kind: "test", identifier: "second")]
        recorder.refresh()
        await recorder.drain()
        let gathered = try await library.spans(from: start, to: .distantFuture)
        #expect(gathered.map(\.identifier) == ["first", "second"])
        #expect(await library.writtenPageCount() == pages)
        let unrelated = EventRecord(kind: "unrelated", deviceID: id, date: start, value: "{}", source: "test")
        await #expect(throws: SQLiteError.self) { try await library.insert(unrelated) }
        #expect(try await library.spans(from: start, to: .distantFuture).isEmpty)
        recorder.refresh()
        await recorder.drain()
        try await library.commit()
        let replayed = try await library.spans(from: start, to: .distantFuture)
        #expect(replayed == gathered)
        await recorder.stop()
    }

    /// While nothing can be saved, what was lost is written again and nothing more is read, so
    /// that it does not grow. Only changes of the rules add to it, up to a limit.
    @Test(.timeLimit(.minutes(1))) func changesThatCannotBeSavedDoNotGrow() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        let library = try Library(location: location, commitInterval: nil)
        let source = Source()
        let recorder = ActivityRecorder(library: library, sources: [source], device: device, clock: TestClock()) { false }
        let database = try SQLiteDatabase.beside(library)
        try database.execute("""
            CREATE TABLE uncommittable (id INTEGER REFERENCES chunk(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER refuse AFTER INSERT ON span WHEN NEW.kind = 'test' BEGIN INSERT INTO uncommittable VALUES (-1); END
            """)
        recorder.start(at: Date(timeIntervalSince1970: 1_000_000))
        for number in 0..<5 {
            source.readings = [StateReading(kind: "test", identifier: "\(number)")]
            recorder.refresh()
            await recorder.drain()
            _ = try? await library.commit()
        }
        try database.execute("DROP TRIGGER refuse")
        recorder.refresh()
        await recorder.drain()
        #expect(recorder.status.isRunning)
        let saved = try await library.spans(from: .distantPast, to: .distantFuture, kinds: ["test"])
        #expect(saved.map(\.identifier) == ["0", "4"])

        try await library.commit()
        try database.execute("CREATE TRIGGER refuse AFTER INSERT ON span BEGIN INSERT INTO uncommittable VALUES (-1); END")
        for number in 0..<70 {
            recorder.configure(isPaused: number.isMultiple(of: 2), excludedBundleIDs: [])
            await recorder.drain()
            _ = try? await library.commit()
        }
        try database.execute("DROP TRIGGER refuse")
        recorder.refresh()
        await recorder.drain()
        #expect(!recorder.status.isRunning, "The log stopped at the limit.")
        await recorder.stop()
    }

    /// No frame is stored while the log cannot start. That shows like any other failure to
    /// save, and ends when the log has started.
    @Test(.timeLimit(.minutes(1))) func framesThatWaitForTheLogToStartAreToldAsNotSaved() async throws {
        let (library, _) = try makeLibrary()
        let source = Source()
        let recorder = ActivityRecorder(library: library, sources: [source], device: device, clock: TestClock()) { false }
        let database = try SQLiteDatabase.beside(library)
        try database.execute("""
            CREATE TRIGGER refuse BEFORE INSERT ON property WHEN NEW.name = 'activityCheckpoint'
            BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END
            """)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: TestClock()) {
            recorder.frontWindow(source, on: $1, at: $0)
        }
        let start = Date(timeIntervalSince1970: 1_000_000)
        recorder.start(at: start)
        let refused = CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["One"]), displayID: 1, date: start.addingTimeInterval(1))
        pipeline.submit(refused)
        await pipeline.seal()
        #expect(refused.outcome.didFail)
        #expect(pipeline.storage == .notStoring(nil))

        try database.execute("DROP TRIGGER refuse")
        recorder.refresh()
        await recorder.drain()
        let saved = CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Two"]), displayID: 1, date: start.addingTimeInterval(3))
        pipeline.submit(saved)
        await pipeline.seal()
        #expect(!saved.outcome.didFail)
        #expect(pipeline.storage == .storing)
        await indexer.drain()
        await recorder.stop()
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func deletingAfterAFailedStopDoesNotRecreateTheOldCheckpoint() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        let library = try Library(location: location, commitInterval: .zero)
        let source = Source()
        let recorder = ActivityRecorder(library: library, sources: [source], device: device, clock: TestClock()) { false }
        let database = try SQLiteDatabase.beside(library)
        try database.execute("""
            CREATE TRIGGER refuse BEFORE UPDATE OF endDate ON span WHEN OLD.kind = 'test'
            BEGIN SELECT RAISE(ABORT, 'stopped'); END
            """)
        let start = Date(timeIntervalSince1970: 1_000_000)
        source.readings = [StateReading(kind: "test", identifier: "first")]
        recorder.start(at: start)
        await recorder.stop(at: start.addingTimeInterval(1))
        #expect(try await library.activityCheckpoint()?.date == start)
        try database.execute("DROP TRIGGER refuse")
        try #require(await library.deleteAll().problem != .notDeleted)
        await recorder.discardDeleted()
        source.readings = []
        recorder.start(at: start.addingTimeInterval(10))
        await recorder.drain()
        #expect(try await library.spans(from: start, to: .distantFuture).isEmpty)
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["ABORT", "ROLLBACK"])
    func aFailedReplacementIsRetriedAtItsOriginalTime(_ action: String) async throws {
        let (library, location) = try makeLibrary()
        let source = Source()
        let recorder = ActivityRecorder(library: library, sources: [source], device: device, clock: TestClock()) { false }
        let start = Date(timeIntervalSince1970: 1_000_000)
        source.readings = [StateReading(kind: "test", identifier: "first")]
        recorder.start(at: start)
        await recorder.drain()
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("""
            CREATE TRIGGER refuse BEFORE INSERT ON span WHEN NEW.kind = 'test'
            BEGIN SELECT RAISE(\(action), 'stopped'); END
            """)
        source.readings = [StateReading(kind: "test", identifier: "second")]
        let replacement = start.addingTimeInterval(10)
        #expect(await recorder.read(source, at: replacement).isEmpty)
        let before = try await library.spans(from: start, to: replacement)
        #expect(before.map(\.identifier) == ["first"] && before.first?.endDate == nil)
        try database.execute("DROP TRIGGER refuse")
        let retry = await recorder.read(source, at: start.addingTimeInterval(20))
        let after = try await library.spans(from: start, to: .distantFuture)
        #expect(after.map(\.identifier) == ["first", "second"])
        #expect(after.map(\.startDate) == [start, replacement])
        #expect(after.map(\.endDate) == [replacement, nil])
        #expect(retry.first?.spanID == after.last?.id)
        await recorder.stop(at: start.addingTimeInterval(30))
    }

    @Test(.timeLimit(.minutes(1))) func aRenamedThingKeepsItsIdentifierAcrossSpans() async throws {
        let (library, _) = try makeLibrary()
        let source = Source()
        let recorder = ActivityRecorder(library: library, sources: [source], device: device, clock: TestClock()) { false }

        source.readings = [StateReading(kind: "test", identifier: "ID-1", value: Value(name: "Laptop"))]
        recorder.start()
        await recorder.drain()
        source.readings = [StateReading(kind: "test", identifier: "ID-1", value: Value(name: "Laptop (2024)"))]
        recorder.refresh(announcing: ["test"])
        await recorder.stop()

        let spans = try await library.spans(from: .distantPast, to: .distantFuture).filter { $0.kind == "test" }
        #expect(spans.map(\.identifier) == ["ID-1", "ID-1"])
        #expect(spans.map(\.value) == [#"{"name":"Laptop"}"#, #"{"name":"Laptop (2024)"}"#])
        #expect(spans.allSatisfy { $0.endDate != nil })
        // The first span began by asking and ended on an announcement: it is as exact as
        // its coarser end. The second began on the announcement.
        #expect(spans.map(\.resolution) == [ActivityRecorder.pollingInterval, 0])
    }

    /// A stretch without input that lasts while the app quits and opens again is one stretch:
    /// the source knows when it began, and each run would otherwise store it whole again.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aStateThatOutlastsRunsIsOneSpan(endsProperly: Bool) async throws {
        let (library, _) = try makeLibrary()
        func at(_ second: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_000_000 + second) }
        let source = Source()
        for run in 0..<3 {
            let opened = at(1000 * Double(run) + 100)
            let recorder = ActivityRecorder(library: library, sources: [source], device: device, clock: TestClock()) { false }
            // Each read works out the same onset anew, some milliseconds off.
            source.readings = [StateReading(kind: "test", began: at(10 - 0.004 * Double(run)))]
            recorder.start(at: opened)
            if endsProperly { await recorder.stop(at: opened + 990) } else { await recorder.drain() }
        }
        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        let held = spans.filter { $0.kind == "test" }
        #expect(held.map(\.startDate) == [at(10)])
        #expect(held.map(\.endDate) == [endsProperly ? at(3090) : nil])
        // The app was still not running in between, and says so.
        #expect(spans.filter { $0.kind == SpanRecord.unavailableKind }.count == 2)
    }

    /// Input that came as the app quit ends one stretch and begins another, which does not
    /// reach back into the first: that one is stored until the run before saw its end.
    @Test(.timeLimit(.minutes(1))) func aStateThatBeganAnewAsTheLastRunEndedIsASpanOfItsOwn() async throws {
        let (library, _) = try makeLibrary()
        func at(_ second: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_000_000 + second) }
        let source = Source()
        for (opened, began) in [(at(100), at(10)), (at(1100), at(996))] {
            let recorder = ActivityRecorder(library: library, sources: [source], device: device, clock: TestClock()) { false }
            source.readings = [StateReading(kind: "test", began: began)]
            recorder.start(at: opened)
            await recorder.stop(at: opened + 900)
        }
        let held = try await library.spans(from: .distantPast, to: .distantFuture, kinds: ["test"])
        #expect(held.map(\.startDate) == [at(10), at(1000)])
        #expect(held.map(\.endDate) == [at(1000), at(2000)])
    }

    @Test(.timeLimit(.minutes(1))) func aRunThatEndedWithoutClosingIsMarkedAsNotAvailable() async throws {
        let (library, _) = try makeLibrary()
        let deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
        let start = Date(timeIntervalSince1970: 1_000_000)
        _ = try await library.insert(SpanRecord(
            kind: "test", deviceID: deviceID, startDate: start, endDate: nil, resolution: 0, identifier: nil, value: "{}", source: "test"
        ))
        try await library.setActivityCheckpoint(ActivityCheckpoint(date: start.addingTimeInterval(120), resolution: 60))

        try await library.resumeActivity(at: start.addingTimeInterval(900), deviceID: deviceID, isPaused: false, source: "test", application: .current)

        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        let left = try #require(spans.first { $0.kind == "test" })
        #expect(left.endDate == start.addingTimeInterval(120))
        #expect(left.resolution == 60)
        let gap = try #require(spans.first { $0.kind == SpanRecord.unavailableKind })
        #expect(gap.startDate == start.addingTimeInterval(120))
        #expect(gap.endDate == start.addingTimeInterval(900))
        #expect(gap.value == StateReading.encoded(ActivityRecorder.NotRunningValue(application: .current)))
    }

    /// The last picture of a run that was interrupted can be of the very moment the run is
    /// ended at. A window that was open then, also one behind the window in front, is still
    /// known as visible at that moment, and no later.
    @Test(.timeLimit(.minutes(1))) func aWindowOfARunThatEndedWithoutClosingIsVisibleAtItsLastMoment() async throws {
        let (library, _) = try makeLibrary()
        let deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
        let start = Date(timeIntervalSince1970: 1_000_000)
        let behind = WindowValue(bundleID: "Private", applicationName: "Private", title: nil, url: nil, displayID: 1, frame: nil, isFront: false)
        _ = try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: deviceID, startDate: start, endDate: nil, resolution: 0, identifier: nil,
            value: StateReading.encoded(behind), source: "test"
        ))
        let last = start.addingTimeInterval(120)
        try await library.setActivityCheckpoint(ActivityCheckpoint(date: last, resolution: 60))

        try await library.resumeActivity(at: start.addingTimeInterval(900), deviceID: deviceID, isPaused: false, source: "test", application: .current)

        let window = try #require(try await library.spans(from: .distantPast, to: .distantFuture).first { $0.kind == SpanRecord.windowKind })
        #expect(window.endDate == Library.firstMoment(after: last))
        #expect(try await library.spans(from: last, to: last, kinds: [SpanRecord.windowKind]).map(\.startDate) == [start])
        #expect(try await library.spans(from: last.addingTimeInterval(0.001), to: last.addingTimeInterval(1), kinds: [SpanRecord.windowKind]).isEmpty)
    }

    /// A run that wrote after its last checkpoint ran until the last thing it wrote: the
    /// stretch it did not run begins there, not at the checkpoint, and does not cover a frame
    /// it captured. The end is as exact as what is left of the checkpoint's resolution.
    @Test(.timeLimit(.minutes(1))) func aRunThatEndedWithoutClosingRanUntilTheLastThingItWrote() async throws {
        let (library, _) = try makeLibrary()
        let deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try await library.insert(SpanRecord(
            kind: "test", deviceID: deviceID, startDate: start, endDate: nil, resolution: 0, identifier: nil, value: "{}", source: "test"
        ))
        try await library.setActivityCheckpoint(ActivityCheckpoint(date: start.addingTimeInterval(120), resolution: 60))
        try await library.insert(EventRecord(
            kind: "test", deviceID: deviceID, date: start.addingTimeInterval(130), identifier: nil, value: "{}", source: "test"
        ))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.insert(FrameRecord(id: 1, date: start.addingTimeInterval(150), chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        // Captured by the next run before its log began: not the run before's.
        try await library.insert(FrameRecord(id: 2, date: start.addingTimeInterval(905), chunkID: 1, chunkIndex: 1, windowSpanID: nil))
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 20)

        try await library.resumeActivity(at: start.addingTimeInterval(900), deviceID: deviceID, isPaused: false, source: "test", application: .current)

        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        let left = try #require(spans.first { $0.kind == "test" })
        #expect(left.endDate == start.addingTimeInterval(150))
        #expect(left.resolution == 30)
        let gap = try #require(spans.first { $0.kind == SpanRecord.unavailableKind })
        #expect(gap.startDate == start.addingTimeInterval(150))
        #expect(gap.endDate == start.addingTimeInterval(900))
        #expect(gap.resolution == 30)
        let last = try await library.moment(at: gap.startDate)
        #expect(last.frame?.reference.id == 1)
        #expect(last.unavailableSources.isEmpty)
        let after = Date(timeIntervalSince1970: gap.startDate.timeIntervalSince1970.nextUp)
        #expect(try await library.moment(at: after).unavailableSources == [gap])
        #expect(try await library.moment(at: start + 900).unavailableSources.isEmpty)
    }

    /// A report of the same Mac can arrive long after a run. Only the log's
    /// own observations tell how long that run lasted.
    @Test(.timeLimit(.minutes(1)), arguments: NowPlayingSource.Method.allCases, [false, true])
    func aSpanOfWhatPlayedLeftOpenEndsWithItsRun(method: NowPlayingSource.Method, hasCheckpoint: Bool) async throws {
        let (library, _) = try makeLibrary()
        let deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
        let start = Date(timeIntervalSince1970: 1_000_000)
        if hasCheckpoint {
            try await library.setActivityCheckpoint(ActivityCheckpoint(date: start.addingTimeInterval(120), resolution: 60))
        }
        _ = try await library.insert(SpanRecord(
            kind: "nowPlaying", deviceID: deviceID, startDate: start.addingTimeInterval(140), endDate: nil, resolution: 0, identifier: nil,
            value: "{}", source: method.rawValue
        ))
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: deviceID, startDate: start.addingTimeInterval(160), endDate: nil,
            resolution: 0, identifier: nil, value: "{}", source: BiomeStream.nowPlaying.source
        ))

        if !hasCheckpoint {
            try await library.insert(EventRecord(
                kind: "test", deviceID: deviceID, date: start.addingTimeInterval(150), identifier: nil, value: "{}", source: "ActivityRecorder"
            ))
        }
        let recorder = ActivityRecorder(library: library, sources: [], device: device, clock: TestClock()) { false }
        recorder.start(at: start.addingTimeInterval(900))
        await recorder.drain()

        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        let reported = try #require(spans.first { $0.isImported })
        #expect(reported.endDate == nil)
        let played = try #require(spans.first { $0.source == method.rawValue })
        #expect(played.endDate == start.addingTimeInterval(hasCheckpoint ? 140 : 150))
        if hasCheckpoint {
            let gap = try #require(spans.first { $0.kind == SpanRecord.unavailableKind })
            #expect(gap.startDate == start.addingTimeInterval(140))
        }
        #expect(try await library.activityCheckpoint()?.date == start.addingTimeInterval(900))
        await recorder.stop(at: start.addingTimeInterval(910))
    }

    /// The run begins when the log is asked to start, not when the command is done: a frame
    /// captured in between is not in the stretch the app did not run. The frame's date and the
    /// stretch's end are both compared as the library holds them.
    @Test(.timeLimit(.minutes(1))) func aRunBeginsWhenItsLogIsAskedToStart() async throws {
        let (library, _) = try makeLibrary()
        let first = ActivityRecorder(library: library, sources: [Source()], device: device, clock: TestClock()) { false }
        first.start()
        await first.stop()
        let held = HeldSource()
        let second = ActivityRecorder(library: library, sources: [held], device: device, clock: TestClock()) { false }
        // The start waits behind a command that is held, as it waits behind other work at a launch.
        second.configure(isPaused: false, excludedBundleIDs: ["com.example.held"])
        second.start()
        // Capture goes on meanwhile: a frame of the new run.
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: Date()))
        try await library.insert(FrameRecord(id: 1, date: Date(), chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)
        held.release.signal()
        await second.drain()
        await second.stop()

        let frame = try #require(try await library.frame(id: 1))
        let gap = try #require(try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.unavailableKind])
            .first { $0.identifier == ActivityRecorder.logIdentifier })
        #expect(try #require(gap.endDate) <= frame.date)
    }

    /// The time the app did not run is a pause when recording was paused at the quit and is
    /// paused at the launch: the setting does not change while the app does not run. Else it
    /// is not running, whatever the setting is at one end.
    @Test(.timeLimit(.minutes(1)), arguments: [(true, true), (true, false), (false, true), (false, false)])
    func theTimeTheAppDidNotRunIsAPauseWhenPausedAtBothEnds(pausedAtQuit: Bool, pausedAtLaunch: Bool) async throws {
        let (library, _) = try makeLibrary()
        let first = ActivityRecorder(library: library, sources: [Source()], device: device, clock: TestClock()) { false }
        // Each run lasts a minute, after the switch is set, with a minute between the runs, so
        // that no stretch is empty.
        let launch = Date().addingTimeInterval(1)
        first.configure(isPaused: pausedAtQuit, excludedBundleIDs: [])
        first.start(at: launch)
        await first.stop(at: launch.addingTimeInterval(60))
        let second = ActivityRecorder(library: library, sources: [Source()], device: device, clock: TestClock()) { false }
        second.configure(isPaused: pausedAtLaunch, excludedBundleIDs: [])
        second.start(at: launch.addingTimeInterval(120))
        await second.stop(at: launch.addingTimeInterval(180))

        let log = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.unavailableKind])
            .filter { $0.identifier == ActivityRecorder.logIdentifier }
        let reasons = log.compactMap { try? JSONDecoder().decode([String: String].self, from: Data($0.value.utf8))["reason"] }
        let gap = pausedAtQuit && pausedAtLaunch ? "paused" : "notRunning"
        #expect(reasons == (pausedAtQuit ? ["paused"] : []) + [gap] + (pausedAtLaunch ? ["paused"] : []))
        let deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
        let pauses = try await library.recordingPauses(deviceID: deviceID)
        // A pause across a quit and a launch is one pause.
        #expect(pauses.ended.count == (pausedAtQuit && pausedAtLaunch ? 1 : [pausedAtQuit, pausedAtLaunch].filter { $0 }.count))
    }

    @Test(.timeLimit(.minutes(1))) func anEarlierDateCannotMoveWritesOfTheSameKindBack() async throws {
        let (library, _) = try makeLibrary()
        let recorder = ActivityRecorder(library: library, sources: [], device: device, clock: TestClock()) { false }
        let first = Date(timeIntervalSince1970: 200)
        let earlier = Date(timeIntervalSince1970: 100)
        recorder.start()
        recorder.record(event: "test", identifier: "1", value: Value(name: "First"), at: first)
        recorder.record(event: "test", identifier: "2", value: Value(name: "Second"), at: earlier)
        recorder.record(event: "other", identifier: "3", value: Value(name: "Other"), at: earlier)
        await recorder.stop()
        let events = try await library.events(from: .distantPast, to: .distantFuture)
        #expect(events.filter { $0.kind == "test" }.map(\.date) == [first, first])
        #expect(events.first { $0.kind == "other" }?.date == earlier)
    }

    @Test(.timeLimit(.minutes(1))) func aPauseEndsEverySpanAndIsStoredAsOne() async throws {
        let (library, _) = try makeLibrary()
        let source = Source()
        source.readings = [StateReading(kind: "test", identifier: "com.example.app", value: Value(name: "App"), bundleID: "com.example.app")]
        let recorder = ActivityRecorder(library: library, sources: [source], device: device, clock: TestClock()) { false }

        recorder.start()
        // The initial observation must have finished before the pause invalidates reads.
        await recorder.drain()
        recorder.configure(isPaused: true, excludedBundleIDs: [])
        recorder.record(event: "launched", identifier: "com.example.app", value: Value(name: "App"))
        recorder.configure(isPaused: false, excludedBundleIDs: ["macCatalyst.com.example.App"])
        recorder.record(event: "launched", identifier: "com.example.app", value: Value(name: "App"), bundleID: "com.example.app")
        recorder.record(event: "launched", identifier: "com.example.other", value: Value(name: "Other"), bundleID: "com.example.other")
        await recorder.stop()

        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        // One span before the pause; none after it, because the app is then excluded.
        #expect(spans.filter { $0.kind == "test" }.count == 1)
        let pause = try #require(spans.first { $0.kind == SpanRecord.unavailableKind })
        #expect(pause.value == #"{"reason":"paused"}"# && pause.endDate != nil && pause.resolution == 0)
        // Nothing is recorded during a pause or about an excluded app.
        #expect(try await library.events(from: .distantPast, to: .distantFuture).map(\.identifier) == ["com.example.other"])
    }

    @Test(.timeLimit(.minutes(1))) func nothingOnTheScreenIsReadWhileEveryDisplaySleeps() async throws {
        let (library, _) = try makeLibrary()
        let screen = ScreenSource()
        screen.readings = [StateReading(kind: "window", identifier: "1", value: Value(name: "Safari"))]
        let other = Source()
        other.readings = [StateReading(kind: "test", value: Value(name: "AC"))]
        let displays = Displays()
        // No read comes between the displays waking and the announcement of it but the
        // test's own: a poll there would find the wake by asking.
        let recorder = ActivityRecorder(
            library: library, sources: [screen, other], device: device, clock: TestClock()
        ) { displays.areAsleep }

        recorder.start()
        await recorder.drain()
        displays.areAsleep = true
        recorder.refresh(announcing: [SessionStateSource.displaysAsleepKind])
        await recorder.drain()
        let readsBeforeSleep = screen.readCount
        recorder.refresh()
        // Capture asks for the window in front by reading the source alone.
        #expect(await recorder.read(screen, at: Date()).isEmpty)
        #expect(screen.readCount == readsBeforeSleep)
        displays.areAsleep = false
        recorder.refresh(announcing: [SessionStateSource.displaysAsleepKind])
        await recorder.stop()
        #expect(screen.readCount > readsBeforeSleep)

        let spans = try await library.spans(from: .distantPast, to: .distantFuture)
        // The window's span ends when the displays sleep and a new one begins when they
        // wake, both on the announcement; the other source is read throughout.
        let windows = spans.filter { $0.kind == "window" }.sorted { $0.startDate < $1.startDate }
        #expect(windows.count == 2)
        let (before, after) = (try #require(windows.first), try #require(windows.last))
        #expect(try #require(before.endDate) <= after.startDate)
        #expect(after.resolution == 0)
        #expect(spans.filter { $0.kind == "test" }.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func captureThatFailedSaysTheScreenIsNotRecorded() async throws {
        let state = CaptureStateBox()
        // A pause, a screen turned off, a missing permission and sleeping displays are reported elsewhere.
        for quiet in [CaptureController.State.paused, .turnedOff, .capturing, .needsPermission, .displaysAsleep] {
            state.set(quiet)
            #expect(await CaptureStateSource(state: state).read().isEmpty)
        }
        state.set(.couldNotStart)
        let reading = try #require(await CaptureStateSource(state: state).read().first)
        #expect(reading.kind == SpanRecord.unavailableKind)
        #expect(reading.identifier == Permission.screenRecording.identifier)
        #expect(reading.value == #"{"reason":"captureFailed"}"#)
        let span = SpanRecord(
            kind: reading.kind, deviceID: 1, startDate: Date(), endDate: nil, resolution: 0, identifier: reading.identifier,
            value: reading.value, source: "test"
        )
        #expect(ActivityController.isUnrecorded(span))
    }

    @Test(.timeLimit(.minutes(1)), .liveSystem) func theSystemSourcesAnswer() async {
        // Reads the real state of this Mac. What it is cannot be asserted; that every
        // source answers with readings of its own kinds can.
        let sources: [any StateSource] = [
            SessionStateSource(isScreenLocked: { SessionStateSource.isScreenLocked }, areDisplaysAsleep: { SessionStateSource.areDisplaysAsleep }),
            InputIdleSource(), AudioStateSource(), CameraStateSource(), SystemStateSource(),
        ]
        for source in sources {
            let readings = await source.read()
            #expect(readings.allSatisfy { source.kinds.contains($0.kind) })
        }
        let source = SystemStateSource()
        await source.readMainThread()
        let system = await source.read()
        #expect(system.contains { $0.kind == SystemStateSource.systemKind })
        #expect(system.contains { $0.kind == SystemStateSource.powerKind })
        #expect(!DeviceIdentity.current.identifier.isEmpty)
    }
}
