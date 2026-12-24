import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import App

/// Windows in the activity log: what the recorder hands the capture pipeline, and what
/// becomes of windows, markers and sizes when recordings are deleted.
@Suite(.temporaryFolder) struct WindowSpanTests {
    /// A source whose windows the test sets.
    private final class Source: StateSource, @unchecked Sendable {
        let kinds: Set<String> = [SpanRecord.windowKind]
        var readings: [StateReading] = []
        func read() async -> [StateReading] { readings }
    }

    private func window(_ id: Int, app: String, title: String, isFront: Bool) -> StateReading {
        StateReading(
            kind: SpanRecord.windowKind, identifier: String(id),
            value: WindowValue(
                bundleID: app, applicationName: app, title: title, url: nil, displayID: 1, frame: [0, 0, 800, 600], isFront: isFront
            ),
            bundleID: app
        )
    }

    private func makeLibrary() throws -> (library: Library, location: LibraryLocation) {
        let directory = TemporaryFolder.current.appending(path: "WindowSpanTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        return (try Library(location: location), location)
    }

    @Test(.timeLimit(.minutes(1))) func newWindowsAndTheirFramesUseTheSameCommit() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        let library = try Library(location: location, commitInterval: nil)
        let source = Source()
        let recorder = ActivityRecorder(
            library: library, sources: [source], device: DeviceIdentity(identifier: "TEST", model: "Test1,1"), clock: TestClock()
        ) { false }
        let start = Date(timeIntervalSince1970: 1_000_000)
        recorder.start(at: start)
        await recorder.drain()
        try await library.insert(ChunkRecord(id: 1, relativePath: "test.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.commit()
        let pages = await library.writtenPageCount()
        for i in 1...20 {
            let date = start.addingTimeInterval(Double(i))
            source.readings = [window(i, app: "editor", title: String(i), isFront: true)]
            guard case .observed(let front?) = await recorder.frontWindow(source, on: 1, at: date).value else {
                Issue.record("A front window should have been observed")
                return
            }
            #expect(front.commit?.outcome == .gathering)
            let frame = FrameRecord(id: Int64(i), date: date, chunkID: 1, chunkIndex: i - 1, windowSpanID: front.spanID)
            try await library.insert(frame, observedUnder: front.commit)
        }
        #expect(await library.writtenPageCount() == pages)
        try await library.commit()
        #expect(await library.writtenPageCount() > pages)
        #expect(try await library.frontWindows(from: start, to: .distantFuture).count == 20)
        await recorder.stop()
    }

    /// The text of the window its test shows, which counts how often it was asked.
    private final class TextSource: StateSource, @unchecked Sendable {
        let kinds: Set<String> = [WindowContentSource.kind]
        var text = ""
        var reads = 0
        func read() async -> [StateReading] {
            reads += 1
            return [StateReading(kind: WindowContentSource.kind, value: ["text": text], bundleID: "browser")]
        }
    }

    /// The text of a page ends with the first picture of the next page, whose own text begins
    /// there. No moment of the new page has the text of the one before.
    @Test(.timeLimit(.minutes(1))) func aNewPageHasItsOwnTextFromItsFirstPicture() async throws {
        let (library, _) = try makeLibrary()
        let source = Source(), text = TextSource()
        let recorder = ActivityRecorder(
            library: library, sources: [source, text], device: DeviceIdentity(identifier: "TEST", model: "Test1,1"), clock: TestClock()
        ) { false }
        let start = Date(timeIntervalSince1970: 1_000_000)
        source.readings = [window(1, app: "browser", title: "First", isFront: true)]
        text.text = "first"
        recorder.start(at: start)
        await recorder.drain()
        let reads = text.reads
        // A picture of the same page is no reason to ask for its text again.
        _ = await recorder.frontWindow(source, on: 1, at: start.addingTimeInterval(1)).value
        await recorder.drain()
        #expect(text.reads == reads)
        source.readings = [window(1, app: "browser", title: "Second", isFront: true)]
        text.text = "second"
        let changed = start.addingTimeInterval(2)
        _ = await recorder.frontWindow(source, on: 1, at: changed).value
        await recorder.drain()
        let spans = try await library.spans(from: start, to: changed.addingTimeInterval(1), kinds: [WindowContentSource.kind])
        #expect(spans.map(\.startDate) == [start, changed])
        #expect(spans.first?.endDate == changed && spans.last?.endDate == nil)
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aFrameCannotUseAWindowIDReassignedAfterRollback() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        let library = try Library(location: location, commitInterval: nil)
        let source = Source()
        let recorder = ActivityRecorder(
            library: library, sources: [source], device: DeviceIdentity(identifier: "TEST", model: "Test1,1"), clock: TestClock()
        ) { false }
        let start = Date(timeIntervalSince1970: 1_000_000)
        recorder.start(at: start)
        await recorder.drain()
        try await library.insert(ChunkRecord(id: 1, relativePath: "test.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.commit()
        let database = try SQLiteDatabase.beside(library)
        try database.execute("""
            CREATE TRIGGER refuse BEFORE INSERT ON frame BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END
            """)
        source.readings = [window(1, app: "editor", title: "Notes", isFront: true)]
        guard case .observed(let front?) = await recorder.frontWindow(source, on: 1, at: start).value else {
            Issue.record("A front window should have been observed")
            return
        }
        let frame = FrameRecord(id: 1, date: start, chunkID: 1, chunkIndex: 0, windowSpanID: front.spanID)
        await #expect(throws: SQLiteError.self) { try await library.insert(frame, observedUnder: front.commit) }
        try database.execute("DROP TRIGGER refuse")
        #expect(front.commit?.outcome == .rolledBack)
        try await library.insert(frontWindow(
            id: front.spanID, bundleID: "other", appName: "Other", windowTitle: nil, url: nil, displayID: 1,
            startDate: start, endDate: start.addingTimeInterval(1)
        ))
        await #expect(throws: Library.ActivityWriteLost.self) { try await library.insert(frame, observedUnder: front.commit) }
        // The frame already has its observation. The foreground can change
        // before the encoder takes it and must not be consulted again.
        source.readings = [window(2, app: "mail", title: "Inbox", isFront: true)]
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: TestClock()) { _, _ in
            Task { .observed(front) }
        }
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Notes"]), displayID: 1, date: start))
        await pipeline.seal()
        await indexer.drain()
        let restored = try #require(try await library.frame(at: start))
        #expect(restored.bundleID == "editor" && restored.windowTitle == "Notes")
        #expect(restored.chunkIndex == 0)
        let linked = try database.query("SELECT windowSpanID FROM frame WHERE id = ?", [restored.id]) { $0.integer(0) }
        #expect(linked.count == 1 && linked.first != front.spanID)
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aReadReturnsTheSpansOfWhatHolds() async throws {
        let (library, _) = try makeLibrary()
        let source = Source()
        let recorder = ActivityRecorder(
            library: library, sources: [source], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1"), clock: TestClock()
        ) { false }
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

        // Before the log is being written there is nothing to point a frame to.
        #expect(await recorder.read(source, at: start).isEmpty)
        recorder.start()
        await recorder.drain()

        source.readings = [window(1, app: "editor", title: "Notes", isFront: true), window(2, app: "mail", title: "Inbox", isFront: false)]
        let first = await recorder.read(source, at: start)
        #expect(first.count == 2)
        let front = try #require(first.first { $0.reading.identifier == "1" })

        // The same windows, read again: the same spans.
        let again = await recorder.read(source, at: start.addingTimeInterval(2))
        #expect(again.first { $0.reading.identifier == "1" }?.spanID == front.spanID)

        // The other window comes to the front: both windows get new spans, and the old ones end.
        source.readings = [window(1, app: "editor", title: "Notes", isFront: false), window(2, app: "mail", title: "Inbox", isFront: true)]
        let later = await recorder.read(source, at: start.addingTimeInterval(4))
        #expect(later.first { $0.reading.identifier == "1" }?.spanID != front.spanID)
        let fronts = try await library.frontWindows(from: start, to: start.addingTimeInterval(10))
        #expect(fronts.map(\.bundleID) == ["editor", "mail"])
        #expect(fronts.first?.endDate == start.addingTimeInterval(4))
        #expect(fronts.last?.endDate == nil)

        // An excluded app's windows are not on record, so nothing is in front.
        recorder.configure(isPaused: false, excludedBundleIDs: ["mail"])
        let excluded = await recorder.read(source, at: start.addingTimeInterval(6))
        #expect(excluded.map(\.reading.identifier) == ["1"])
        await recorder.stop()
    }

    private struct ChangingWindow: StateSource {
        let held: TestSuspension
        let current: StateReading
        let kinds: Set<String> = [SpanRecord.windowKind]

        func read() async -> [StateReading] {
            await held.suspendOnce()
            return [current]
        }
    }

    /// Two tabs can have the same title: the window is asked at every read, and not while
    /// its app is excluded.
    @Test func theSameWindowIsAskedForItsAddressAtEveryRead() async {
        let source = WindowStateSource(reader: .none)
        let reads = Mutex(0)
        func address() async -> String? {
            await source.content(of: "macCatalyst.com.example.mail") { _ in
                .answered(("address-\(reads.withLock { $0 += 1; return $0 })", nil))
            }.url
        }
        #expect(await address() == "address-1")
        #expect(await address() == "address-2")
        source.setExcludedApps(ExcludedApps(["com.example.Mail"], counterparts: { _ in [] }))
        #expect(await address() == nil)
        #expect(reads.withLock { $0 } == 2)
        source.setExcludedApps(.none)
        #expect(await address() == "address-3")
    }

    /// An address that was being read while the app was excluded, or while the log paused,
    /// is of the observation before, and is not given.
    @Test func anAddressReadAcrossAnExclusionIsNotGiven() async {
        let source = WindowStateSource(reader: .none)
        let read = await source.content(of: "com.example.mail") { _ in
            source.setExcludedApps(ExcludedApps(["com.example.Mail"], counterparts: { _ in [] }))
            source.setExcludedApps(.none)
            return .answered(("address-during", nil))
        }
        #expect(read.url == nil)
        let paused = await source.content(of: "com.example.mail") { _ in
            source.stopListening()
            return .answered(("address-during", nil))
        }
        #expect(paused.url == nil)
        #expect(await source.content(of: "com.example.mail") { _ in .answered(("address-after", nil)) }.url == "address-after")
    }

    /// What was found before does not stand for a read that has no answer, that finds
    /// nothing, or that the app may not make.
    @Test func anEarlierAddressNeverStandsForTheLackOfOne() async {
        let source = WindowStateSource(reader: .none)
        let reads = Mutex(0)
        func content(_ answer: Asked<(url: String?, document: String?)>, isAllowed: Bool = true) async -> (url: String?, document: String?) {
            await source.content(of: "com.example.mail", isAllowed: isAllowed) { _ in
                reads.withLock { $0 += 1 }
                return answer
            }
        }
        #expect(await content(.answered(("address", "/tmp/a.txt"))) == ("address", "/tmp/a.txt"))
        #expect(await content(.unanswered) == (nil, nil))
        #expect(await content(.answered((nil, "/tmp/a.txt"))) == (nil, "/tmp/a.txt"))
        #expect(await content(.answered(("address", nil)), isAllowed: false) == (nil, nil))
        #expect(reads.withLock { $0 } == 3)
        #expect(await content(.answered(("later", nil))) == ("later", nil))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aFrameWithAnInterruptedWindowReadIsDiscarded(previousWindow: Bool) async throws {
        let (library, _) = try makeLibrary()
        let source = Source()
        if previousWindow { source.readings = [window(1, app: "mail", title: "Inbox", isFront: true)] }
        let recorder = ActivityRecorder(library: library, sources: [source], clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        let held = TestSuspension()
        defer { held.release() }
        let editor = ChangingWindow(held: held, current: window(2, app: "editor", title: "Notes", isFront: true))
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: TestClock()) { date, display in
            recorder.frontWindow(editor, on: display, at: date)
        }
        let date = Date()
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Notes"]), displayID: 1, date: date))
        let seal = Task { await pipeline.seal() }
        try await held.waitForArrival(during: seal)
        recorder.configure(isPaused: false, excludedBundleIDs: ["EDITOR"])
        held.release()
        await seal.value
        await recorder.stop()
        await indexer.drain()
        let stored = try await library.identifierSeeds()
        #expect(stored.frame == 0)
        #expect(stored.chunk == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aQueuedFrameKeepsItsWindowWhenTheAppIsExcluded() async throws {
        let (library, _) = try makeLibrary()
        let source = Source()
        source.readings = [window(1, app: "editor", title: "Notes", isFront: true)]
        let recorder = ActivityRecorder(library: library, sources: [source], clock: TestClock()) { false }
        recorder.start()
        await recorder.drain()
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let held = TestSuspension()
        defer { held.release() }
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds(), clock: TestClock()) { date, display in
            let observation = recorder.frontWindow(source, on: display, at: date)
            return Task {
                let answer = await observation.value
                await held.suspendOnce()
                return answer
            }
        }
        let date = Date()
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Notes"]), displayID: 1, date: date))
        let seal = Task { await pipeline.seal() }
        try await held.waitForArrival(during: seal)
        recorder.configure(isPaused: false, excludedBundleIDs: ["editor"])
        await recorder.drain()
        held.release()
        await seal.value
        await indexer.drain()

        #expect(try await library.frame(at: date)?.bundleID == "editor")
        await recorder.stop()
    }

    @Test(.timeLimit(.minutes(1))) func deletingOldRecordingsKeepsWhatRemainingFramesNeed() async throws {
        let (library, _) = try makeLibrary()
        func date(_ day: Double) -> Date { Date(timeIntervalSince1970: day * 86_400) }
        // A window in front from day 1 to day 2, with a frame in an old chunk and one in a
        // chunk that is kept; and a window that only the old chunk shows.
        try await library.insert(frontWindow(
            id: 1, bundleID: "a", appName: "A", windowTitle: nil, url: nil, displayID: 1, startDate: date(1), endDate: date(2)
        ))
        try await library.insert(frontWindow(
            id: 2, bundleID: "b", appName: "B", windowTitle: nil, url: nil, displayID: 1, startDate: date(1), endDate: date(1.5)
        ))
        for (id, start) in [(Int64(1), date(1)), (2, date(1.9))] {
            try await library.insert(ChunkRecord(id: id, relativePath: "\(id).mov", displayID: 1, width: 10, height: 10, startDate: start))
        }
        try await library.insert(FrameRecord(id: 1, date: date(1), chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: date(1.2), chunkID: 1, chunkIndex: 1, windowSpanID: 2))
        try await library.insert(FrameRecord(id: 3, date: date(11), chunkID: 2, chunkIndex: 0, windowSpanID: 1))
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        try await library.addMarker(at: date(1.1))
        try await library.addMarker(at: date(12))

        try await library.purge(before: date(10)).requireComplete()

        let windows = try await library.frontWindows(from: date(0), to: date(20))
        #expect(windows.map(\.id) == [1])
        #expect(try await library.frame(at: date(11))?.bundleID == "a")
        // The marker on the deleted recording went with it.
        #expect(try await library.markerDates(from: date(0), to: date(20)) == [date(12)])
    }

    /// The source lists windows from front to back, and only one of them is the one in use.
    @Test(.timeLimit(.minutes(1))) func aFrameHasTheWindowInFrontOnItsOwnDisplay() async throws {
        let (library, _) = try makeLibrary()
        func reading(_ id: Int, app: String, display: UInt32, others: [UInt32]? = nil, isFront: Bool = false) -> StateReading {
            var value = WindowValue(bundleID: app, applicationName: app, title: nil, url: nil, displayID: display, frame: [0, 0, 8, 6], isFront: isFront)
            value.otherDisplayIDs = others
            var reading = StateReading(kind: SpanRecord.windowKind, identifier: String(id), value: value, bundleID: app)
            reading.frontDisplays = Set(front.filter { $0.value == id }.keys.map { UInt32($0) })
            return reading
        }
        // Window 9 is of an excluded app, in front on display 6, and has no reading.
        let front = WindowStateSource.front(
            of: [(1, [2]), (2, [1]), (3, [2]), (4, [3, 4]), (9, [6]), (5, [6])], focused: 2
        ).mapValues { Int($0) }
        let source = Source()
        source.readings = [
            reading(5, app: "behind", display: 6), reading(1, app: "chat", display: 2), reading(2, app: "editor", display: 1, isFront: true),
            reading(3, app: "mail", display: 2), reading(4, app: "map", display: 3, others: [4]),
        ]
        let recorder = ActivityRecorder(library: library, sources: [source], clock: TestClock()) { false }
        let start = Date()
        recorder.start(at: start)
        await recorder.drain()
        for (display, app) in [(UInt32(1), "editor"), (2, "chat"), (3, "map"), (4, "map"), (5, nil), (6, nil)] as [(UInt32, String?)] {
            guard case .observed(let window) = await recorder.frontWindow(source, on: display, at: start.addingTimeInterval(1)).value else {
                Issue.record("The windows should have been read")
                continue
            }
            let spans = try await library.spans(from: start, to: .distantFuture, kinds: [SpanRecord.windowKind])
            let front = try spans.first { $0.id == window?.spanID }.map { try JSONDecoder().decode(WindowValue.self, from: Data($0.value.utf8)) }
            #expect(front?.bundleID == app)
        }
        await recorder.stop()
    }

    /// The apps recorded in front, the one used last first, each by the name of its latest
    /// window in front. An app whose windows were only ever behind another is not one of them.
    @Test(.timeLimit(.minutes(1))) func recordedAppsAreListedByTheirLatestWindowInFront() async throws {
        let (library, _) = try makeLibrary()
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func record(_ id: Int64, app: String, name: String, minutes: Double, isFront: Bool) async throws {
            let value = WindowValue(
                bundleID: app, applicationName: name, title: nil, url: nil, displayID: 1, frame: nil, isFront: isFront
            )
            let date = start.addingTimeInterval(minutes * 60)
            try await library.insert(SpanRecord(
                id: id, kind: SpanRecord.windowKind, deviceID: try await library.deviceID(identifier: "test-device", model: "Test"),
                startDate: date, endDate: date.addingTimeInterval(30), resolution: 0, identifier: nil,
                value: StateReading.encoded(value), source: "Tests"
            ))
        }
        try await record(1, app: "a", name: "A", minutes: 0, isFront: true)
        try await record(2, app: "b", name: "B", minutes: 1, isFront: true)
        try await record(3, app: "a", name: "A 2", minutes: 2, isFront: true)
        try await record(4, app: "b", name: "B behind", minutes: 3, isFront: false)
        try await record(5, app: "c", name: "C", minutes: 4, isFront: false)

        let applications = try await library.applications()
        #expect(applications.map(\.bundleID) == ["a", "b"])
        #expect(applications.map(\.name) == ["A 2", "B"])
    }

    @Test(.timeLimit(.minutes(1))) func diskUsageCountsEveryFileOfTheLibrary() async throws {
        let (library, location) = try makeLibrary()
        let before = try await library.statistics().byteCount
        let model = location.directory.appending(path: "Models/test/weights.bin")
        try FileManager.default.createDirectory(at: model.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 1_000_000).write(to: model)
        #expect(try await library.statistics().byteCount >= before + 1_000_000)
    }

    /// Reads the windows really on screen. What they are depends on the Mac; the reading
    /// must be well formed and have at most one window in front.
    @Test(.timeLimit(.minutes(1)), .liveSystem) func theSystemListsWindows() async throws {
        let readings = await WindowStateSource(reader: .none).read()
        let windows = try readings.map { try JSONDecoder().decode(WindowValue.self, from: Data($0.value.utf8)) }
        #expect(windows.filter(\.isFront).count <= 1)
        #expect(readings.allSatisfy { $0.identifier != nil && $0.kind == SpanRecord.windowKind })
    }

    /// The system lists the windows behind the lock screen as on screen. A picture of the lock
    /// screen shows none of them, so none may be recorded as its window.
    @Test(.timeLimit(.minutes(1))) func noWindowIsOnScreenWhileItIsLocked() async {
        #expect(await WindowStateSource(reader: .none, isScreenLocked: { true }).read().isEmpty)
    }

    /// Opens a copy of a real library when `TEST_RUNNER_LIBRARY_COPY_DIRECTORY` names its
    /// folder, which migrates it, and checks that what was recorded is all still there.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["LIBRARY_COPY_DIRECTORY"] != nil))
    func aRealLibraryMigrates() async throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIBRARY_COPY_DIRECTORY"]!)
        let library = try Library(location: LibraryLocation(directory: directory))
        let seeds = try await library.identifierSeeds()
        #expect(seeds.frame > 0)
        let windows = try await library.frontWindows(from: .distantPast, to: .distantFuture)
        #expect(!windows.isEmpty)
        let applications = try await library.applications()
        #expect(!applications.isEmpty)
        let layout = TimelineLayout(windows: windows, now: Date())
        #expect(!layout.spans.isEmpty)
        // Every app that was recorded can still be searched for, and its frames name it.
        let bundleID = try #require(applications.first?.bundleID)
        let results = try await library.search(SearchQuery(bundleIDs: [bundleID]))
        #expect(!results.isEmpty && results.allSatisfy { $0.frame?.bundleID == bundleID })
        // A page that was recorded with its address is found by the address.
        if let host = windows.compactMap(\.url).compactMap({ URL(string: $0)?.host() }).last {
            let found = try await library.search(SearchQuery(text: host))
            #expect(found.contains { $0.frame?.url?.contains(host) == true })
        }
        // The vectors of its entries and of its pictures are in their stores, each as it was written.
        let location = LibraryLocation(directory: directory)
        let folders = (try? FileManager.default.contentsOfDirectory(at: location.entryVectorsDirectory, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            let store = try VectorStore(directory: folder, format: .signedBytes, dimension: EmbeddingModel.dimension)
            #expect(store.count > 0)
            #expect(try store.verify() == 0)
            #expect(store.storedIdentifiers.count <= store.count)
            print("Vectors of entries/\(folder.lastPathComponent): \(store.count)")
        }
        // Every picture has its vector, and no vector is without its picture. The pictures' store is
        // in the format their provenance wrote it in, which a later preparation replaces; whatever
        // the format, a row of `identifiers` begins with the identifier, in 16 bytes.
        if let folder = try? FileManager.default.contentsOfDirectory(at: location.pictureVectorsDirectory, includingPropertiesForKeys: nil).first {
            let rows = try Data(contentsOf: folder.appending(path: "identifiers"))
            let stored = Set(stride(from: 0, to: rows.count, by: 16).map { offset in
                rows.withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: Int64.self)) }
            })
            let database = try SQLiteDatabase(url: location.databaseURL)
            #expect(stored == Set(try database.query("SELECT id FROM picture") { $0.integer(0) }))
            print("Pictures: \(stored.count)")
        }
        // Every sound is a track of a file that is on disk, and every sentence names a track that is.
        let sounds = try await library.sounds(from: .distantPast, to: .distantFuture)
        for sound in sounds {
            #expect(FileManager.default.fileExists(atPath: location.soundURL(relativePath: sound.relativePath).path))
        }
        let speech = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        let kinds = Set(sounds.map(\.track.kind))
        #expect(speech.allSatisfy { kinds.contains($0.identifier ?? "") })
        print("Sounds: \(sounds.count) in \(Set(sounds.map(\.relativePath)).count) files, \(speech.count) sentences")
        print("Migrated library: \(seeds.frame) frames, \(windows.count) windows, \(applications.count) apps, \(layout.spans.count) bars, \(layout.gaps.count) gaps")
    }
}

/// Which frame stands for a moment when more than one display is recorded, and what is
/// known about a frame's text.
@Suite(.temporaryFolder) struct FrameQueryTests {
    private func makeLibrary() throws -> (library: Library, location: LibraryLocation) {
        let directory = TemporaryFolder.current.appending(path: "FrameQueryTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        return (try Library(location: location), location)
    }

    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

    /// Two displays. Display 2 last changed long before the user's window moved to it.
    @Test(.timeLimit(.minutes(1))) func theFrameShownIsTheActiveDisplaysLatest() async throws {
        let (library, _) = try makeLibrary()
        for display in [Int64(1), 2] {
            try await library.insert(ChunkRecord(
                id: display, relativePath: "\(display).mov", displayID: UInt32(display), width: 10, height: 10, startDate: date(0)
            ))
        }
        try await library.insert(frontWindow(
            id: 1, bundleID: "a", appName: "A", windowTitle: nil, url: nil, displayID: 1, startDate: date(0), endDate: date(100)
        ))
        try await library.insert(frontWindow(
            id: 2, bundleID: "b", appName: "B", windowTitle: nil, url: nil, displayID: 2, startDate: date(100), endDate: nil
        ))
        // Display 2 gave one frame at 10 s, while the window in front was on display 1.
        try await library.insert(FrameRecord(id: 1, date: date(10), chunkID: 2, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: date(90), chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        // After the move, display 1 changes again; display 2 still shows what it showed.
        try await library.insert(FrameRecord(id: 3, date: date(110), chunkID: 1, chunkIndex: 1, windowSpanID: 2))
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)

        #expect(try await library.frame(at: date(95))?.id == 2)
        #expect(try await library.frame(at: date(120))?.id == 1)
        // Before anything is on record, the first frame there is.
        #expect(try await library.frame(at: date(-5))?.id == 1)

        let neighbors = try await library.neighbors(of: try #require(try await library.frame(id: 2)))
        #expect(neighbors.before.isEmpty && neighbors.after.map(\.id) == [3])
    }

    @Test(.timeLimit(.minutes(1))) func aFrameSaysWhetherItsTextWasRead() async throws {
        let (library, _) = try makeLibrary()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(0)))
        for id in [Int64(1), 2, 3, 4, 5] {
            try await library.insert(FrameRecord(id: id, date: date(Double(id)), chunkID: 1, chunkIndex: Int(id) - 1, windowSpanID: nil))
        }
        try await library.sealChunk(id: 1, frameCount: 5, byteCount: 1)
        let content = FrameContent(lines: [FrameContent.Line(text: "Words", box: CGRect(x: 0, y: 0, width: 0.1, height: 0.1))])
        try await library.setReading(content.reading, forFrame: 1)
        try await library.setTextState(.read, forFrame: 2)
        try await library.setTextState(.unreadable, forFrame: 3)
        try await library.setTextState(.unfinished, forFrame: 4)

        #expect(try await library.textProgress() == (read: 3, total: 5))
        // A chunk at a time, the chunk of the newest frame first, its frames in the order it
        // holds them; frames nobody has tried come before those whose reading did not finish.
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: date(10)))
        for id in [Int64(6), 7] {
            try await library.insert(FrameRecord(id: id, date: date(Double(id)), chunkID: 2, chunkIndex: Int(id) - 6, windowSpanID: nil))
        }
        try await library.sealChunk(id: 2, frameCount: 2, byteCount: 1)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [6, 7])
        for id in [Int64(6), 7] { try await library.setTextState(.read, forFrame: id) }
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [5])
        try await library.setTextState(.read, forFrame: 5)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [4])
    }

    /// A frame that was passed over when it was captured is read later from its chunk.
    @Test(.timeLimit(.minutes(1))) func framesPassedOverAreReadLater() async throws {
        let (library, _) = try makeLibrary()
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Postponed reading"]), displayID: 1, date: date(0)))
        await pipeline.seal()
        await indexer.drain()
        // Forget that the frame was read, to stand for one that was passed over.
        let frame = try #require(try await library.frame(at: date(0)))
        try await library.setTextState(.notRead, forFrame: frame.id)
        #expect(try await library.framesAwaitingText(limit: 10).count == 1)

        let later = TextIndexer(
            library: library, clock: TestClock(), reader: TestReader(linesOfStoredFrames: ["Postponed reading"])
        )
        #expect(await later.readWaitingFrames())
        #expect(try await library.framesAwaitingText(limit: 10).isEmpty)
        #expect(try await library.search(SearchQuery(text: "postponed")).contains { $0.frame?.id == frame.id })
    }

    /// A frame not read in time is unfinished, whether it was read as it was captured or
    /// from its chunk, and is read again once reading is quick enough.
    @Test(.timeLimit(.minutes(1))) func framesNotReadInTimeAreReadAgain() async throws {
        let (library, _) = try makeLibrary()
        let slow = TestReader(duration: .seconds(3600))
        let clock = TestClock()
        let indexer = TextIndexer(library: library, recognitionTimeLimit: .milliseconds(10), backgroundTimeLimit: .milliseconds(10), clock: clock, reader: slow)
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Slow reading"]), displayID: 1, date: date(0)))
        // The reading's time limit passes.
        await clock.advance(by: .milliseconds(10))
        await pipeline.seal()
        await indexer.drain()
        #expect(try await library.framesAwaitingText(limit: 10).count == 1)
        #expect(try await library.textProgress() == (read: 0, total: 1))

        let busyClock = TestClock()
        let busy = TextIndexer(library: library, recognitionTimeLimit: .milliseconds(10), backgroundTimeLimit: .milliseconds(10), clock: busyClock, reader: slow)
        async let limitPasses: Void = busyClock.advance(by: .milliseconds(10))
        #expect(await busy.readWaitingFrames() == false)
        await limitPasses
        #expect(try await library.framesAwaitingText(limit: 10).count == 1)

        let quiet = TextIndexer(
            library: library, clock: TestClock(), reader: TestReader(linesOfStoredFrames: ["Slow reading"])
        )
        #expect(await quiet.readWaitingFrames())
        #expect(try await library.framesAwaitingText(limit: 10).isEmpty)
        #expect(try await library.search(SearchQuery(text: "slow")).count == 1)
    }

    /// Reads a frame in `requests` requests to read, each taking `duration` on the limit's clock.
    private struct RequestsReader: TextReader {
        let requests: Int
        let duration: Duration
        /// Told when a request begins.
        let started: AsyncStream<Void>.Continuation
        var provenance: String { "requests-reader" }
        func prepare() async throws {}
        func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound, checkpoint: Checkpoint?) async throws -> FrameText {
            for _ in 0..<requests {
                started.yield()
                let duration = duration
                try await limit.run { try await limit.clock.sleep(for: duration) }
            }
            return FrameText(content: FrameContent(lines: TestImages.lines(of: pixelBuffer) ?? []), record: nil)
        }
    }

    /// The time limit is of each request to read, not of a frame: a frame read in two
    /// requests, each in time, is read, though the two together take longer than the limit.
    @Test(.timeLimit(.minutes(1))) func theTimeLimitIsOfEachRequest() async throws {
        let (library, _) = try makeLibrary()
        let clock = TestClock()
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let indexer = TextIndexer(
            library: library, recognitionTimeLimit: .seconds(10), backgroundTimeLimit: .seconds(10), clock: clock, reader: RequestsReader(requests: 2, duration: .seconds(8), started: start)
        )
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Read in two requests"]), displayID: 1, date: date(0)))
        var requests = started.makeAsyncIterator()
        for _ in 0..<2 {
            _ = await requests.next()
            await clock.advance(by: .seconds(8))
        }
        await pipeline.seal()
        await indexer.drain()
        #expect(try await library.textProgress() == (read: 1, total: 1))
        #expect(try await library.search(SearchQuery(text: "requests")).count == 1)
    }

    /// A request that takes long while nobody waits for it is not given up on: its frame is read.
    @Test(.timeLimit(.minutes(1))) func aSlowRequestInTheBackgroundIsWaitedFor() async throws {
        let (library, _) = try makeLibrary()
        let clock = TestClock()
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let indexer = TextIndexer(library: library, clock: clock, reader: RequestsReader(requests: 1, duration: .seconds(60), started: start))
        let pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { _ in nil }
        pipeline.submit(CaptureSample(pixelBuffer: TestImages.pixelBuffer(lines: ["Read slowly"]), displayID: 1, date: date(0)))
        for await _ in started { break }
        await clock.advance(by: .seconds(60))
        await pipeline.seal()
        // Awaited from background priority, since a wait from above raises the frame.
        await Task(priority: .background) { await indexer.drain() }.result.get()
        #expect(try await library.textProgress() == (read: 1, total: 1))
        #expect(try await library.search(SearchQuery(text: "slowly")).count == 1)
    }

    /// A frame whose reading did not finish more often waits behind those that did not finish
    /// fewer times, however new it is, so that a frame that never finishes holds up no other.
    @Test func aFrameTriedMoreOftenWaitsBehind() async throws {
        let (library, _) = try makeLibrary()
        for chunk in [Int64(1), 2] {
            try await library.insert(ChunkRecord(id: chunk, relativePath: "\(chunk).mov", displayID: 1, width: 10, height: 10, startDate: date(Double(chunk) * 10)))
            for index in [Int64(1), 2] {
                let id = (chunk - 1) * 2 + index
                try await library.insert(FrameRecord(id: id, date: date(Double(id) * 10), chunkID: chunk, chunkIndex: Int(index) - 1, windowSpanID: nil))
            }
            try await library.sealChunk(id: chunk, frameCount: 2, byteCount: 1)
        }
        try await library.setTextState(.unfinished, forFrame: 4)
        try await library.setTextState(.unfinished, forFrame: 4)
        try await library.setTextState(.unfinished, forFrame: 3)
        try await library.setTextState(.unfinished, forFrame: 1)
        // Not read first, the newest chunk first.
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [2])
        try await library.setTextState(.read, forFrame: 2)
        // Then the unfinished, tried once: frame 3 of the newer chunk, without frame 4 of the same
        // chunk, tried twice; then frame 1; frame 4 last.
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [3])
        try await library.setTextState(.read, forFrame: 3)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [1])
        try await library.setTextState(.read, forFrame: 1)
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [4])
        // A frame read is no longer counted as tried: read again by another reader, the frames
        // of a chunk wait together, however often they were tried before.
        try await library.setTextState(.read, forFrame: 4)
        try await library.prepareText(for: "another-reader")
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [3, 4])
    }

    /// Frames that wait are given up without being read, so that what waits cannot hold up
    /// quitting; they stay not read, and what is enqueued afterwards is begun as before.
    /// The first frame's reading lasts until it is given up, so that the two behind it are
    /// still waiting when the frames are given up, however busy the Mac is.
    @Test(.timeLimit(.minutes(1))) func framesThatWaitCanBeGivenUp() async throws {
        let (library, _) = try makeLibrary()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(0)))
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader(duration: .seconds(3600), started: start))
        for id in [Int64(1), 2, 3] {
            try await library.insert(FrameRecord(id: id, date: date(Double(id)), chunkID: 1, chunkIndex: Int(id) - 1, windowSpanID: nil))
        }
        try await library.sealChunk(id: 1, frameCount: 3, byteCount: 1)
        var readings = started.makeAsyncIterator()
        indexer.enqueue(frameID: 1, displayID: 1, pixelBuffer: TestImages.pixelBuffer(lines: ["Frame number 1"]))
        _ = await readings.next()
        for id in [Int64(2), 3] {
            indexer.enqueue(frameID: id, displayID: 1, pixelBuffer: TestImages.pixelBuffer(lines: ["Frame number \(id)"]))
        }
        indexer.giveUpWaitingFrames()
        await indexer.drain()
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id).sorted() == [1, 2, 3])

        // What is enqueued afterwards is begun as before.
        indexer.enqueue(frameID: 3, displayID: 1, pixelBuffer: TestImages.pixelBuffer(lines: ["Frame number 3"]))
        _ = await readings.next()
        indexer.giveUpWaitingFrames()
        await indexer.drain()
    }

    /// A raise reaches the frames captured since its time and no others: those are read
    /// without being asked for, and the older ones stay waiting.
    @Test(.timeLimit(.minutes(1))) func aRaiseReadsTheFramesSinceItsTime() async throws {
        let (library, _) = try makeLibrary()
        for chunk in [Int64(1), 2] {
            try await library.insert(ChunkRecord(id: chunk, relativePath: "\(chunk).mov", displayID: 1, width: 10, height: 10, startDate: date(Double(chunk) * 10)))
            for index in [Int64(1), 2] {
                let id = (chunk - 1) * 2 + index
                try await library.insert(FrameRecord(id: id, date: date(Double(id) * 10), chunkID: chunk, chunkIndex: Int(index) - 1, windowSpanID: nil))
            }
            try await library.sealChunk(id: chunk, frameCount: 2, byteCount: 1)
        }
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [3, 4])
        #expect(try await library.framesAwaitingText(limit: 10, since: date(25)).map(\.frame.id) == [3, 4])
        #expect(try await library.framesAwaitingText(limit: 10, since: date(40)).map(\.frame.id) == [4])
        #expect(try await library.framesAwaitingText(limit: 10, since: date(15)).map(\.frame.id) == [3, 4])
        #expect(try await library.framesAwaitingText(limit: 10, since: date(41)).isEmpty)
        #expect(try await library.framesAwaitingPictures(limit: 10, since: date(40)).map(\.id) == [4])
        #expect(try await library.framesAwaitingPictures(limit: 10, since: date(41)).isEmpty)
        #expect(try await library.framesAwaiting(since: date(15)) == (text: 3, pictures: 3))
        #expect(try await library.framesAwaiting(since: date(41)) == (text: 0, pictures: 0))

        // The chunks have no files here, so a frame that is tried is found unreadable and waits no more.
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader())
        #expect(await indexer.raise(since: date(25)))
        indexer.lower()
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [1, 2])
        #expect(try await library.framesAwaiting(since: date(0)) == (text: 2, pictures: 4))
    }

    /// The frame being read when the frames are given up is stopped at once, not let finish,
    /// so that quitting is not held up; it stays not read, not taken for one whose reading
    /// did not finish. Reading here would otherwise take an hour.
    @Test(.timeLimit(.minutes(1))) func theFrameInWorkIsStoppedWhenGivenUp() async throws {
        let (library, _) = try makeLibrary()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(0)))
        for id in [Int64(1), 2] {
            try await library.insert(FrameRecord(id: id, date: date(Double(id)), chunkID: 1, chunkIndex: Int(id) - 1, windowSpanID: nil))
        }
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        try await library.setTextState(.unfinished, forFrame: 2)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let indexer = TextIndexer(library: library, clock: TestClock(), reader: TestReader(duration: .seconds(3600), started: start))
        indexer.enqueue(frameID: 1, displayID: 1, pixelBuffer: TestImages.pixelBuffer(lines: ["In work"]))
        for await _ in started { break }
        indexer.giveUpWaitingFrames()
        await indexer.drain()
        // Not read comes before unfinished: the frame given up is still not read.
        #expect(try await library.framesAwaitingText(limit: 10).map(\.frame.id) == [1])
    }
}

@Suite(.temporaryFolder) struct FrameSizeTests {
    @Test func aFrameOfTheSameDisplayFillsIt() {
        #expect(FrameView.fittedSize(pixelWidth: 3024, pixelHeight: 1964, scale: 2, in: CGSize(width: 1512, height: 982)) == CGSize(width: 1512, height: 982))
    }

    @Test func aSmallerFrameKeepsItsSize() {
        #expect(FrameView.fittedSize(pixelWidth: 1920, pixelHeight: 1080, scale: 1, in: CGSize(width: 2560, height: 1440)) == CGSize(width: 1920, height: 1080))
    }

    @Test func aLargerFrameIsFittedInProportion() {
        let size = FrameView.fittedSize(pixelWidth: 5120, pixelHeight: 2880, scale: 2, in: CGSize(width: 1512, height: 982))
        #expect(abs(size.width - 1512) < 0.001 && abs(size.height - 850.5) < 0.001)
    }
}
