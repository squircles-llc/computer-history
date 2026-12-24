import Foundation
import Synchronization
import Testing
@testable import App

/// What the importer stores of a Biome store that the test writes, pass after pass.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct BiomeImporterTests {
    private typealias Fixture = BiomeFixture

    /// The date now as the importer sees it: it stands still while a test runs.
    private let now = Date()
    /// A whole second an hour before `now`, so that every date is stored and read back exactly.
    private var base: Date { Date(timeIntervalSince1970: (now.timeIntervalSince1970 - 3600).rounded(.down)) }
    private let phone = "11111111-AAAA-BBBB-CCCC-000000000001"
    private let tablet = "22222222-AAAA-BBBB-CCCC-000000000002"
    private let mac = DeviceIdentity(identifier: "TEST-MAC", model: "Mac1,1")

    private final class Settings: @unchecked Sendable {
        var isOn = true
        var cutoff: Date?
    }

    private struct Setup {
        let library: Library
        let fixture: BiomeFixture
        var importer: BiomeImporter
        let settings: Settings
        let now: Date

        /// The app started again, as after an update: an importer with nothing in memory.
        mutating func relaunch(as device: DeviceIdentity) {
            importer = BiomeImporter(
                library: library, recorder: ReadyImportLog(), store: fixture.store, device: device, isOn: { [settings] in settings.isOn },
                cutoff: { [settings] in settings.cutoff }, now: { [now] in now }
            )
        }
    }

    private func makeSetup(commitInterval: Duration? = Library.standardCommitInterval) throws -> Setup {
        let folder = TemporaryFolder.current.appending(path: "Import-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library")), device: mac, commitInterval: commitInterval)
        let fixture = BiomeFixture(directory: folder.appending(path: "Biome"))
        let settings = Settings()
        let importer = BiomeImporter(
            library: library, recorder: ReadyImportLog(), store: fixture.store, device: mac, isOn: { settings.isOn },
            cutoff: { settings.cutoff }, now: { [now] in now }
        )
        return Setup(library: library, fixture: fixture, importer: importer, settings: settings, now: now)
    }

    private func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

    private func spans(_ library: Library, _ kind: String) async throws -> [SpanRecord] {
        try await library.spans(from: Date(timeIntervalSince1970: 0), to: Date().addingTimeInterval(86_400), kinds: [kind])
    }

    private func events(_ library: Library, _ kind: String) async throws -> [EventRecord] {
        try await library.events(from: Date(timeIntervalSince1970: 0), to: Date().addingTimeInterval(86_400)).filter { $0.kind == kind }
    }

    // MARK: What each stream says

    @Test func anotherDevicesAppsInFrontBecomeSpansOfThatDevice() async throws {
        let setup = try makeSetup()
        try setup.fixture.writePeers([.init(identifier: phone, platform: 2, build: "24C65"), .init(identifier: "THIS-MAC-SYNC", isThisDevice: true, platform: 4, build: "26A100")])
        try setup.fixture.write([
            Fixture.appInFocus("com.apple.mobilesafari", starting: true, at: at(0)),
            Fixture.appInFocus("com.apple.mobilesafari", starting: false, at: at(60)),
            Fixture.appInFocus("com.apple.MobileSMS", starting: true, at: at(100)),
            // No record says that Messages left the front: it did when Mail came, at the latest.
            Fixture.appInFocus("com.apple.mobilemail", starting: true, at: at(130)),
        ], to: .appInFocus, device: phone)
        // Which app was in front on this Mac is what the window spans say.
        try setup.fixture.write([Fixture.appInFocus("com.apple.Safari", starting: true, at: at(0))], to: .appInFocus)

        let report = await setup.importer.read()[.appInFocus]
        #expect(report?.recordCount == 4)
        #expect(report?.rowCount == 3)
        #expect(report?.fault == nil)

        let focus = try await spans(setup.library, SpanRecord.appFocusKind)
        #expect(focus.map(\.identifier) == ["com.apple.mobilesafari", "com.apple.MobileSMS", "com.apple.mobilemail"])
        #expect(focus.map(\.startDate) == [at(0), at(100), at(130)])
        #expect(focus.map(\.endDate) == [at(60), at(130), nil])
        #expect(focus.map(\.resolution) == [0, 30, 0])
        #expect(focus.allSatisfy { $0.source == "Biome.App.InFocus" && $0.isImported })
        let value = try JSONDecoder().decode(AppFocusValue.self, from: Data(focus[0].value.utf8))
        #expect(value.focusType == "App")
        #expect(value.displayType == "MainDisplay")
        #expect(value.applicationVersion == "1.2")

        let devices = try await setup.library.devices()
        let device = try #require(devices.first { $0.syncIdentifier == phone })
        #expect(device.platform == "iPhone")
        #expect(device.systemBuild == "24C65")
        #expect(device.identifier == nil)
        #expect(focus.allSatisfy { $0.deviceID == device.id })
        // This Mac's row is the one the app records on, now with the identifier the sync gives it.
        let this = try #require(devices.first { $0.identifier == mac.identifier })
        #expect(this.syncIdentifier == "THIS-MAC-SYNC")
        #expect(this.platform == "MacPortable")
        #expect(devices.count == 2)
    }

    /// The place in a file moves on only with records that are saved. A run of records that
    /// is lost is read again.
    @Test func recordsThatCouldNotBeSavedAreReadAgain() async throws {
        var setup = try makeSetup(commitInterval: nil)
        let library = setup.library
        // The device is known from before.
        try setup.fixture.write([Fixture.notification(from: "com.example.app", at: at(-60))], to: .notificationUsage, device: phone)
        _ = await setup.importer.read()
        try await library.commit()
        let count = 600
        try setup.fixture.write((0..<count).map {
            Fixture.appInFocus("com.apple.mobilesafari", starting: $0.isMultiple(of: 2), at: at(TimeInterval($0)))
        }, to: .appInFocus, device: phone)
        let database = try SQLiteDatabase.beside(library)
        try database.execute("""
            CREATE TABLE uncommittable (id INTEGER REFERENCES chunk(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER refuse AFTER INSERT ON span WHEN NEW.startDate = \(at(0).timeIntervalSince1970)
            BEGIN INSERT INTO uncommittable VALUES (-1); END
            """)
        // A commit waits behind each run of records, before the next one.
        setup.importer = BiomeImporter(
            library: library, recorder: ReadyImportLog(), store: setup.fixture.store, device: mac, isOn: { true }, cutoff: { nil }, now: { [now] in now },
            beforeBatchCommit: { _ in Task(priority: .userInitiated) { try? await library.commit() } }
        )
        _ = await setup.importer.read()
        try? await library.commit()
        try database.execute("DROP TRIGGER refuse")
        _ = await setup.importer.read()
        let focus = try await spans(library, SpanRecord.appFocusKind)
        #expect(focus.count == count / 2)
        #expect(focus.first?.startDate == at(0))
        try await library.close()
    }

    @Test func whatPlayedBecomesSpansThatEndWhenItStopsOrChanges() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([
            Fixture.nowPlaying("First", state: 1, storeIdentifier: "1", at: at(0)),
            // The same item reported again, as the system does when the elapsed time is set.
            Fixture.nowPlaying("First", state: 1, storeIdentifier: "1", at: at(20)),
            Fixture.nowPlaying("Second", state: 1, storeIdentifier: "2", at: at(200)),
            Fixture.nowPlaying("Second", state: 2, storeIdentifier: "2", at: at(260)),
            Fixture.nowPlaying("Second", state: 3, storeIdentifier: "2", at: at(270)),
            // A record that names no app is of nothing that plays.
            Fixture.nowPlaying(nil, state: 1, bundleID: "", storeIdentifier: nil, at: at(300)),
        ], to: .nowPlaying, device: phone)
        try setup.fixture.write([Fixture.nowPlaying("On the Mac", state: 1, storeIdentifier: nil, at: at(10))], to: .nowPlaying)
        _ = await setup.importer.read()

        let playing = try await spans(setup.library, SpanRecord.nowPlayingKind)
        #expect(playing.count == 3)
        let phoneID = try #require(try await setup.library.devices().first { $0.syncIdentifier == phone }?.id)
        let onPhone = playing.filter { $0.deviceID == phoneID }
        #expect(onPhone.map(\.startDate) == [at(0), at(200)])
        #expect(onPhone.map(\.endDate) == [at(200), at(260)])
        #expect(onPhone.map(\.resolution) == [0, 0])
        let value = try JSONDecoder().decode(NowPlayingValue.self, from: Data(onPhone[0].value.utf8))
        #expect(value.title == "First")
        #expect(value.artist == "An Artist")
        #expect(value.duration == 215)
        #expect(value.outputDevices == [NowPlayingValue.OutputDevice(type: "Bluetooth", identifier: "AA:BB:CC:DD:EE:FF")])
        // This Mac's own record is taken, on the row of this Mac, and stays open.
        let onMac = try #require(playing.first { $0.deviceID != phoneID })
        #expect(onMac.endDate == nil)
        #expect(try await setup.library.devices().first { $0.id == onMac.deviceID }?.identifier == mac.identifier)
    }

    private func startLog(_ library: Library, at date: Date, turnedOff: Set<RecordingSwitch> = []) -> ActivityRecorder {
        let log = ActivityRecorder(library: library, sources: [], device: mac, clock: TestClock()) { false }
        log.configure(isPaused: false, excludedBundleIDs: [], turnedOff: turnedOff, at: date)
        log.start(at: date)
        return log
    }

    @Test func whatTheUserTurnedOffIsNotRead() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        func configure(_ turnedOff: Set<RecordingSwitch>, at date: Date) {
            setup.importer.configure(turnedOff: turnedOff) {
                log.configure(isPaused: false, excludedBundleIDs: [], turnedOff: turnedOff, at: date)
                return log.submitted()
            }
        }
        try setup.fixture.write([
            Fixture.nowPlaying("Import off", state: 1, storeIdentifier: "0", at: at(0)),
            Fixture.nowPlaying("On the Phone", state: 1, storeIdentifier: "1", at: at(5)),
        ], to: .nowPlaying, device: phone)
        try setup.fixture.write([Fixture.nowPlaying("On the Mac", state: 1, storeIdentifier: "2", at: at(10))], to: .nowPlaying)
        configure([.reportedActivity], at: at(0))
        #expect(await setup.importer.read().isEmpty)
        #expect(try await setup.library.importedRecordCounts(source: BiomeStream.nowPlaying.source).isEmpty)

        configure([.nowPlaying], at: at(5))
        let report = await setup.importer.read()[.nowPlaying]
        #expect(report?.turnedOffCount == 2)
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.identifier) == ["1"])

        // A play dated before Now Playing is on again is left out too.
        try setup.fixture.write([
            Fixture.nowPlaying("On the Mac", state: 1, storeIdentifier: "2", at: at(10)),
            Fixture.nowPlaying("While Off", state: 1, storeIdentifier: "3", at: at(20)),
        ], to: .nowPlaying)
        configure([], at: at(30))
        #expect(await setup.importer.read()[.nowPlaying]?.turnedOffCount == 1)
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.identifier) == ["1"])
        await log.stop()
    }

    @Test func quittingCancelsAndDrainsThePassAndPreventsAnotherStart() async throws {
        let setup = try makeSetup()
        let held = TestSuspension()
        defer { held.release() }
        let cancelled = Mutex(false)
        let importer = BiomeImporter(
            library: setup.library, recorder: ReadyImportLog(), store: setup.fixture.store, device: mac, isOn: { true },
            cutoff: {
                await held.suspendOnce()
                cancelled.withLock { $0 = Task.isCancelled }
                return nil
            }, now: { [now] in now }
        )
        try setup.fixture.write([Fixture.notification(from: "com.example", at: at(1))], to: .notificationUsage, device: phone)
        let pass = Task { await importer.read() }
        try await held.waitForArrival(during: pass)
        importer.beginTermination()
        await importer.settle()
        held.release()
        await importer.finishTermination()
        #expect(cancelled.withLock { $0 })
        #expect(await pass.value.isEmpty)
        await importer.start()
        importer.readSoon()
        #expect(await importer.read().isEmpty)
        #expect(try await setup.library.importedRecordCounts(source: BiomeStream.notificationUsage.source).isEmpty)
    }

    @Test func turningOffTheImportInvalidatesAPassBeforeItsFirstBatch() async throws {
        let setup = try makeSetup()
        let suspended = TestSuspension()
        let importer = BiomeImporter(
            library: setup.library, recorder: ReadyImportLog(), store: setup.fixture.store, device: mac, isOn: { true },
            cutoff: { await suspended.suspendOnce(); return nil }, now: { [now] in now }
        )
        let count = BiomeImporter.batchSize + 1
        try setup.fixture.write((0..<count).map {
            Fixture.notification(from: "com.example", identifier: String($0), at: at(Double($0)))
        }, to: .notificationUsage, device: phone)
        let pass = Task { await importer.read() }
        defer { suspended.release() }
        try await suspended.waitForArrival(during: pass)
        importer.configure(turnedOff: [.reportedActivity])
        suspended.release()
        _ = await pass.value
        let source = BiomeStream.notificationUsage.source
        #expect(try await setup.library.importedRecordCounts(source: source).isEmpty)
        #expect(try await events(setup.library, EventRecord.notificationKind).isEmpty)
        importer.configure(turnedOff: [])
        #expect(await importer.read()[.notificationUsage]?.rowCount == count)
    }

    @Test(arguments: [false, true], [0, 1])
    func aChangeInsideTheBatchRollsBackBothRowsAndCursor(excludeApp: Bool, committedBatches: Int) async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        await log.drain()
        let exclusion = at(Double(committedBatches * BiomeImporter.batchSize))
        let batches = Mutex(0)
        let importer = BiomeImporter(
            library: setup.library, recorder: ReadyImportLog(), store: setup.fixture.store, device: mac, isOn: { true },
            cutoff: { nil }, now: { [now] in now },
            beforeBatchCommit: { importer in
                // The library cannot yield its actor with a savepoint open. Interrupt
                // the commit synchronously, after even the cursor has moved.
                let batch = batches.withLock { count in
                    defer { count += 1 }
                    return count
                }
                guard batch == committedBatches else { return }
                if excludeApp {
                    importer.configure(turnedOff: []) {
                        log.configure(isPaused: false, excludedBundleIDs: ["com.example.Secret"], at: exclusion)
                        return log.submitted()
                    }
                } else {
                    importer.configure(turnedOff: [.reportedActivity])
                }
            }
        )
        let committed = committedBatches * BiomeImporter.batchSize
        let earlier = (0..<committed).map {
            Fixture.notification(from: "com.example.news", identifier: String($0), at: at(Double($0)))
        }
        try setup.fixture.write(earlier + [
            Fixture.notification(from: "com.example.secret", identifier: "private", at: at(Double(committed))),
            Fixture.notification(from: "com.example.mail", identifier: "mail", at: at(Double(committed + 1))),
        ], to: .notificationUsage, device: phone)

        _ = await importer.read()
        #expect(batches.withLock { $0 } == committedBatches + 1)
        let source = BiomeStream.notificationUsage.source
        let interrupted = try await setup.library.importedRecordCounts(source: source)
        #expect(interrupted.values.flatMap { $0.values } == (committed == 0 ? [] : [committed]))
        let expected = (0..<committed).map { String($0) }
        #expect(try await events(setup.library, EventRecord.notificationKind).compactMap(\.identifier) == expected)

        if !excludeApp { importer.configure(turnedOff: []) }
        let report = await importer.read()[.notificationUsage]
        #expect(report?.rowCount == (excludeApp ? 1 : 2))
        let saved = try await events(setup.library, EventRecord.notificationKind)
        #expect(saved.compactMap(\.identifier) == expected + (excludeApp ? ["mail"] : ["private", "mail"]))
        let counts = try await setup.library.importedRecordCounts(source: source)
        #expect(counts.values.flatMap { $0.values } == [committed + 2])
    }

    @Test func aBatchQueuedBeforeDeletionCannotAdvanceTheCursorOrRestoreRows() async throws {
        let setup = try makeSetup()
        let library = setup.library
        let revision = library.importRevision.current
        let id = try await library.deviceID(identifier: mac.identifier, model: mac.model)
        let source = BiomeStream.notificationUsage.source
        let fact = ImportedFact(change: .event(kind: EventRecord.notificationKind, identifier: nil, value: "{}"), date: at(0))
        let batch = ImportBatch(
            source: source, folder: "local", segment: "1", deviceID: id, recordCount: 1,
            records: [.init(offset: 0, length: 1, fact: fact)]
        )
        try await library.deleteAll().requireComplete()
        await #expect(throws: CancellationError.self) { try await library.store(batch, revision: revision) }
        #expect(try await library.importedRecordCounts(source: source).isEmpty)
        #expect(try await events(library, EventRecord.notificationKind).isEmpty)
    }

    @Test func switchesClipOpenPlaysAndFilterLateReportsAcrossLaunches() async throws {
        let setup = try makeSetup()
        let first = startLog(setup.library, at: at(-1))
        await first.drain()
        try setup.fixture.write([Fixture.nowPlaying("Open", state: 1, storeIdentifier: "1", at: at(0))], to: .nowPlaying)
        _ = await setup.importer.read()

        // The log writes even when the importer has no permission to read the store.
        setup.settings.isOn = false
        first.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [.reportedActivity], at: at(100))
        await first.drain()
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(100)])
        first.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [.reportedActivity, .nowPlaying], at: at(110))
        first.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [.reportedActivity], at: at(120))
        await first.stop(at: at(150))
        #expect(await setup.importer.read().isEmpty)
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(100)])
        try await setup.library.close()

        let reopened = try Library(location: setup.library.location, device: mac)
        let second = startLog(reopened, at: at(195), turnedOff: [.reportedActivity])
        second.configure(isPaused: false, excludedBundleIDs: [], at: at(200))
        second.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [.nowPlaying], at: at(300))
        second.configure(isPaused: false, excludedBundleIDs: [], at: at(400))
        await second.stop(at: at(450))
        try await reopened.close()

        let library = try Library(location: setup.library.location, device: mac)
        let later = BiomeImporter(
            library: library, recorder: ReadyImportLog(), store: setup.fixture.store, device: mac, isOn: { true },
            cutoff: { nil }, now: { [now] in now }
        )
        #expect(try await spans(library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(100)])
        _ = await later.read()
        #expect(try await spans(library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(100)])
        try setup.fixture.write([
            Fixture.nowPlaying("Import off", state: 1, storeIdentifier: "2", at: at(100)),
            Fixture.nowPlaying("Both off", state: 1, storeIdentifier: "3", at: at(115)),
            Fixture.nowPlaying("Before launch", state: 1, storeIdentifier: "4", at: at(190)),
            Fixture.nowPlaying("Between", state: 1, storeIdentifier: "5", at: at(200)),
            Fixture.nowPlaying("Stopped", state: 2, storeIdentifier: "5", at: at(320)),
            Fixture.nowPlaying("Playback off", state: 1, storeIdentifier: "6", at: at(330)),
            Fixture.nowPlaying("After", state: 1, storeIdentifier: "7", at: at(400)),
        ], to: .nowPlaying, segment: "700000000000001")
        try setup.fixture.write([Fixture.nowPlaying("Phone", state: 1, storeIdentifier: "8", at: at(330))], to: .nowPlaying, device: phone)
        let report = await later.read()[.nowPlaying]
        #expect(report?.turnedOffCount == 5)
        let thisMac = try await library.deviceID(identifier: mac.identifier, model: mac.model)
        let plays = try await spans(library, SpanRecord.nowPlayingKind)
        let local = plays.filter { $0.deviceID == thisMac }
        #expect(local.map(\.identifier) == ["1", "5", "7"])
        #expect(local.map(\.endDate) == [at(100), at(300), nil])
        #expect(plays.filter { $0.deviceID != thisMac }.map(\.identifier) == ["8"])
    }

    @Test func turningOffOtherDevicesCutsReportsFromEveryDevice() async throws {
        let setup = try makeSetup()
        let library = setup.library
        let log = startLog(library, at: at(-1))
        await log.drain()
        let app = Fixture.appInFocus("com.example.reader", starting: true, at: at(0))
        try setup.fixture.write([app], to: .appInFocus, device: phone)
        try setup.fixture.write([Fixture.nowPlaying("Before", state: 1, at: at(10))], to: .nowPlaying, device: tablet)
        _ = await setup.importer.read()

        log.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [.reportedActivity], at: at(100))
        await log.drain()
        for kind in [SpanRecord.appFocusKind, SpanRecord.nowPlayingKind] {
            #expect(try await spans(library, kind).map(\.endDate) == [at(100)])
        }
        log.configure(isPaused: false, excludedBundleIDs: [], at: at(200))
        await log.stop(at: at(300))
        try setup.fixture.write([
            app,
            Fixture.appInFocus("com.example.hidden", starting: true, at: at(150)),
            Fixture.appInFocus("com.example.reader", starting: false, at: at(220)),
        ], to: .appInFocus, device: phone)
        try setup.fixture.write([
            Fixture.focus("first", starting: true, at: at(70)),
            Fixture.focus("second", starting: true, at: at(110)),
            Fixture.focus("first", starting: false, at: at(230)),
        ], to: .focusMode)
        try setup.fixture.write([
            Fixture.notification(from: "com.example", identifier: "AT-OFF", at: at(100)),
            Fixture.notification(from: "com.example", identifier: "AT-ON", at: at(200)),
        ], to: .notificationUsage, device: phone)
        try setup.fixture.write([Fixture.notification(from: "com.example", at: at(130))], to: .notificationUsage)
        try setup.fixture.write([
            Fixture.interaction(type: "INStartCallIntent", contentHash: 1, duration: 200, at: at(80)),
            Fixture.interaction(type: "INStartCallIntent", contentHash: 2, duration: 20, at: at(160)),
        ], to: .callHistory, device: tablet)

        let reports = await setup.importer.read()
        #expect(reports[.notificationUsage]?.turnedOffCount == 2)
        #expect(try await events(library, EventRecord.notificationKind).map(\.identifier) == ["AT-ON"])
        for kind in [SpanRecord.appFocusKind, SpanRecord.nowPlayingKind, SpanRecord.focusKind, SpanRecord.interactionKind] {
            #expect(try await spans(library, kind).map(\.endDate) == [at(100)])
        }
        let again = await setup.importer.read()
        #expect(again.values.allSatisfy { $0.isEmpty })
    }

    @Test func onlyThisMacsSwitchesLimitItsImports() async throws {
        let setup = try makeSetup()
        let library = setup.library
        let elsewhere = try await library.deviceID(identifier: "OTHER-MAC", model: mac.model)
        for source in [RecordingSwitch.nowPlaying, .reportedActivity] {
            try await library.insert(SpanRecord(
                kind: SpanRecord.unavailableKind, deviceID: elsewhere, startDate: at(0), endDate: nil, resolution: 0,
                identifier: source.logIdentifier, value: #"{"reason":"turnedOff"}"#, source: "ActivityRecorder"
            ))
        }
        let log = startLog(library, at: at(100), turnedOff: [.nowPlaying])
        await log.drain()
        try setup.fixture.writePeers([.init(identifier: "THIS-MAC-SYNC", isThisDevice: true, platform: 4, build: "26A100")])
        try setup.fixture.write([
            Fixture.nowPlaying("Before", state: 1, storeIdentifier: "1", at: at(90)),
            Fixture.nowPlaying("At switch", state: 1, storeIdentifier: "2", at: at(100)),
            Fixture.nowPlaying("Later", state: 1, storeIdentifier: "3", at: at(300)),
        ], to: .nowPlaying)
        try setup.fixture.write([Fixture.nowPlaying("Same Mac", state: 1, at: at(120))], to: .nowPlaying, device: "THIS-MAC-SYNC")
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "LOCAL", at: at(200))], to: .notificationUsage)
        let reports = await setup.importer.read()
        #expect(reports[.nowPlaying]?.turnedOffCount == 3)
        #expect(try await spans(library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(100)])
        #expect(try await events(library, EventRecord.notificationKind).map(\.identifier) == ["LOCAL"])
        await log.stop()
    }

    @Test func turningOffNowPlayingEndsOnlyTheLocalPlayWithoutPermission() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        await log.drain()
        try setup.fixture.write([Fixture.nowPlaying("Local", state: 1, at: at(0))], to: .nowPlaying)
        try setup.fixture.write([Fixture.nowPlaying("Remote", state: 1, at: at(1))], to: .nowPlaying, device: phone)
        _ = await setup.importer.read()
        setup.settings.isOn = false
        log.configure(isPaused: false, excludedBundleIDs: [], turnedOff: [.nowPlaying], at: at(30))
        await log.drain()

        let thisMac = try await setup.library.deviceID(identifier: mac.identifier, model: mac.model)
        let plays = try await spans(setup.library, SpanRecord.nowPlayingKind)
        #expect(plays.filter { $0.deviceID == thisMac }.map(\.endDate) == [at(30)])
        #expect(plays.filter { $0.deviceID != thisMac }.map(\.endDate) == [nil])
        await log.stop(at: at(60))
    }

    @Test func aQuickPauseCutsEveryDeviceWithoutAnImportPass() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        await log.drain()
        try setup.fixture.write([Fixture.focus("local", starting: true, at: at(0))], to: .focusMode)
        try setup.fixture.write([Fixture.focus("remote", starting: true, at: at(1))], to: .focusMode, device: phone)
        _ = await setup.importer.read()
        setup.settings.isOn = false
        log.configure(isPaused: true, excludedBundleIDs: [], at: at(30))
        log.configure(isPaused: false, excludedBundleIDs: [], at: at(50))
        await log.drain()

        let thisMac = try await setup.library.deviceID(identifier: mac.identifier, model: mac.model)
        let states = try await spans(setup.library, SpanRecord.focusKind)
        let local = states.filter { $0.deviceID == thisMac }
        #expect(local.map(\.startDate) == [at(0), at(50)])
        #expect(local.map(\.endDate) == [at(30), nil])
        let remote = states.filter { $0.deviceID != thisMac }
        #expect(remote.map(\.startDate) == [at(1), at(50)])
        #expect(remote.map(\.endDate) == [at(30), nil])
        await log.stop(at: at(60))
    }

    @Test func aDelayedEndCanShortenAPlayClippedAtTheSwitch() async throws {
        let setup = try makeSetup()
        let first = Fixture.nowPlaying("Before", state: 1, at: at(0))
        try setup.fixture.write([first], to: .nowPlaying)
        _ = await setup.importer.read()
        let log = startLog(setup.library, at: at(50), turnedOff: [.nowPlaying])
        await log.drain()
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(50)])

        log.configure(isPaused: false, excludedBundleIDs: [], at: at(70))
        await log.stop(at: at(80))
        try setup.fixture.write([
            first, Fixture.nowPlaying("Before", state: 2, at: at(30)), Fixture.nowPlaying("Before", state: 2, at: at(80)),
        ], to: .nowPlaying)
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(30)])
    }

    @Test(arguments: [RecordingSwitch.nowPlaying, .reportedActivity])
    func turningOffASourceWhilePausedDoesNotReopenTheEarlierPlay(_ source: RecordingSwitch) async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        await log.drain()
        try setup.fixture.write([Fixture.nowPlaying("Before", state: 1, at: at(0))], to: .nowPlaying)
        _ = await setup.importer.read()
        log.configure(isPaused: true, excludedBundleIDs: [], at: at(20))
        await log.drain()
        _ = await setup.importer.read()
        log.configure(isPaused: true, excludedBundleIDs: [], turnedOff: [source], at: at(30))
        log.configure(isPaused: true, excludedBundleIDs: [], at: at(40))
        log.configure(isPaused: false, excludedBundleIDs: [], at: at(50))
        await log.stop(at: at(60))
        let off = try await spans(setup.library, SpanRecord.unavailableKind).filter { $0.identifier == source.logIdentifier }
        #expect(off.map(\.startDate) == [at(30)])
        #expect(off.map(\.endDate) == [at(40)])
        #expect(off.map(\.value) == [#"{"reason":"turnedOff"}"#])
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(20)])
    }

    /// Stores what the app read playing on this Mac, as the log stores it.
    private func recordedPlay(_ library: Library, from start: Date, to end: Date?, storeIdentifier: String = "1440857781") async throws {
        let deviceID = try await library.deviceID(identifier: mac.identifier, model: mac.model)
        let value = NowPlayingValue(bundleID: "com.apple.Music", title: "Recorded", storeIdentifier: storeIdentifier)
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: deviceID, startDate: start, endDate: end, resolution: 0,
            identifier: storeIdentifier, value: StateReading.encoded(value), source: NowPlayingSource.Method.helper.rawValue
        ))
    }

    /// Where the app recorded a play on this Mac itself, the system's record of the same play
    /// makes no row; what it says of another item, or of another device, is kept.
    @Test func whatTheAppRecordedPlayingOnThisMacIsKeptInPlaceOfTheReport() async throws {
        let setup = try makeSetup()
        try await recordedPlay(setup.library, from: at(0), to: at(100))
        try setup.fixture.write([
            // Dated a second after the app's own record, as two processes hear of one change.
            Fixture.nowPlaying("Recorded", state: 1, at: at(1)),
            Fixture.nowPlaying("Recorded", state: 2, at: at(100)),
            Fixture.nowPlaying("Another", state: 1, storeIdentifier: "2", at: at(200)),
        ], to: .nowPlaying)
        try setup.fixture.write([Fixture.nowPlaying("Recorded", state: 1, at: at(1))], to: .nowPlaying, device: phone)

        let report = await setup.importer.read()[.nowPlaying]
        #expect(report?.recordedCount == 1)
        let thisMac = try await setup.library.deviceID(identifier: mac.identifier, model: mac.model)
        let onMac = try await spans(setup.library, SpanRecord.nowPlayingKind).filter { $0.deviceID == thisMac }
        #expect(onMac.map(\.source) == [NowPlayingSource.Method.helper.rawValue, BiomeStream.nowPlaying.source])
        #expect(onMac.map(\.startDate) == [at(0), at(200)])
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).filter { $0.deviceID != thisMac }.map(\.startDate) == [at(1)])
    }

    /// A report can reach beyond the app's own play at either end. Its original
    /// start survives until the system supplies the end, even in a later pass.
    @Test func aReportKeepsTheTimeOutsideEveryRecording() async throws {
        let setup = try makeSetup()
        try await recordedPlay(setup.library, from: at(100), to: at(120))
        try await recordedPlay(setup.library, from: at(300), to: at(320))
        let first = Fixture.nowPlaying("Recorded", state: 1, at: at(99))
        try setup.fixture.write([first], to: .nowPlaying)
        _ = await setup.importer.read()
        let open = try await spans(setup.library, SpanRecord.nowPlayingKind).filter(\.isImported)
        #expect(open.map(\.startDate) == [at(99)])
        #expect(open.map(\.endDate) == [nil])
        try setup.fixture.write([first, Fixture.nowPlaying("Recorded", state: 2, at: at(900))], to: .nowPlaying)
        _ = await setup.importer.read()
        _ = await setup.importer.read()
        let parts = try await spans(setup.library, SpanRecord.nowPlayingKind).filter(\.isImported)
        #expect(parts.map(\.startDate) == [at(99), at(120), at(320)])
        #expect(parts.map(\.endDate) == [at(100), at(300), at(900)])
        #expect(Set(parts.map(\.value)).count == 1)
        let value = try JSONDecoder().decode(NowPlayingValue.self, from: Data(try #require(parts.first).value.utf8))
        #expect(value.reading != nil)
        #expect(try await setup.library.reportedDevices().first?.recordCount == 1)
    }

    /// An older report may lie within a longer recording whose end falls
    /// beyond the entire batch, with other recordings already stored after it.
    @Test func anEarlierReportFindsTheRecordingAcrossItsLastDate() async throws {
        let setup = try makeSetup()
        try await recordedPlay(setup.library, from: at(40), to: at(80))
        try await recordedPlay(setup.library, from: at(100), to: at(120))
        try setup.fixture.write([
            Fixture.nowPlaying("Recorded", state: 1, at: at(20)),
            Fixture.nowPlaying("Recorded", state: 2, at: at(60)),
        ], to: .nowPlaying)
        _ = await setup.importer.read()
        let parts = try await spans(setup.library, SpanRecord.nowPlayingKind).filter(\.isImported)
        #expect(parts.map(\.startDate) == [at(20)])
        #expect(parts.map(\.endDate) == [at(40)])
    }

    /// The end of the app's own record may arrive last, either from the log or
    /// from its checkpoint when the next run recovers an interrupted play.
    @Test(arguments: [false, true]) func aReportContinuesAfterALocalPlayEnds(recovered: Bool) async throws {
        let setup = try makeSetup()
        let library = setup.library
        try await recordedPlay(library, from: at(300), to: nil)
        try setup.fixture.write([
            Fixture.nowPlaying("Recorded", state: 1, at: at(250)),
            Fixture.nowPlaying("Recorded", state: 2, at: at(350)),
        ], to: .nowPlaying)
        _ = await setup.importer.read()
        let playing = try await spans(library, SpanRecord.nowPlayingKind)
        #expect(playing.map(\.startDate) == [at(250), at(300)])
        #expect(playing.map(\.endDate) == [at(350), nil])
        let log = try #require(playing.last)
        if recovered {
            try await library.setActivityCheckpoint(ActivityCheckpoint(date: at(320), resolution: 5))
            try await library.resumeActivity(
                at: at(400), deviceID: log.deviceID, isPaused: false, source: "ActivityRecorder", otherSources: [log.source], application: .current
            )
        } else {
            let reading = StateReading(kind: log.kind, identifier: log.identifier, value: log.value)
            _ = try await library.recordActivity(
                .init(ends: [(reading, at(320), 0)]), deviceID: log.deviceID, open: [reading: log.id], after: nil
            )
        }
        let parts = try await spans(library, SpanRecord.nowPlayingKind).filter(\.isImported)
        #expect(parts.map(\.startDate) == [at(250), at(320)])
        #expect(parts.map(\.endDate) == [at(300), at(350)])
        #expect(parts.map(\.resolution) == (recovered ? [5, 5] : [0, 0]))
    }

    @Test func aPauseAndARecordingEachRemoveOnlyTheirOwnTime() async throws {
        let setup = try makeSetup()
        try await recordedPlay(setup.library, from: at(10), to: at(15))
        try await notRecording(setup.library, from: at(20), to: at(30), reason: ActivityRecorder.pausedReason)
        try await recordedPlay(setup.library, from: at(40), to: at(45))
        try setup.fixture.write([
            Fixture.nowPlaying("Recorded", state: 1, at: at(5)),
            Fixture.nowPlaying("Recorded", state: 2, at: at(55)),
        ], to: .nowPlaying)
        _ = await setup.importer.read()
        let parts = try await spans(setup.library, SpanRecord.nowPlayingKind).filter(\.isImported)
        #expect(parts.map(\.startDate) == [at(5), at(15), at(30), at(45)])
        #expect(parts.map(\.endDate) == [at(10), at(20), at(40), at(55)])
        #expect(try await setup.library.reportedDevices().first?.recordCount == 1)
    }

    @Test func replacingTheFirstPieceOfAPlayKeepsItsReportAfterAPause() async throws {
        let setup = try makeSetup()
        try await recordedPlay(setup.library, from: at(5), to: at(20))
        try await notRecording(setup.library, from: at(20), to: at(30), reason: ActivityRecorder.pausedReason)
        try setup.fixture.write([
            Fixture.nowPlaying("Recorded", state: 1, at: at(5)),
            Fixture.nowPlaying("Recorded", state: 2, at: at(55)),
        ], to: .nowPlaying)
        let report = await setup.importer.read()[.nowPlaying]
        #expect(report?.recordedCount == 0)
        #expect(report?.rowCount == 1)
        let parts = try await spans(setup.library, SpanRecord.nowPlayingKind).filter(\.isImported)
        #expect(parts.map(\.startDate) == [at(30)])
        #expect(parts.map(\.endDate) == [at(55)])
        #expect(try await setup.library.reportedDevices().first?.recordCount == 1)
    }

    /// This Mac's newest records of what played wait until the app's own record of the same
    /// play is surely written.
    @Test func thisMacsNewestPlaysWait() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([Fixture.nowPlaying("Now", state: 1, at: now.addingTimeInterval(-1))], to: .nowPlaying)
        try setup.fixture.write([Fixture.nowPlaying("Now", state: 1, at: now.addingTimeInterval(-1))], to: .nowPlaying, device: phone)
        _ = await setup.importer.read()
        let playing = try await spans(setup.library, SpanRecord.nowPlayingKind)
        let thisMac = try await setup.library.deviceID(identifier: mac.identifier, model: mac.model)
        #expect(playing.count == 1)
        #expect(playing.allSatisfy { $0.deviceID != thisMac })
    }

    @Test func aFocusBecomesASpanAndRecordsOfTheOlderVersionSayNothing() async throws {
        let setup = try makeSetup()
        let mode = "5A5A5A5A-0000-0000-0000-000000000001"
        try setup.fixture.write([
            Fixture.focus("old", starting: true, at: at(-10), version: 1),
            Fixture.focus(mode, starting: true, at: at(0)),
            Fixture.focus(mode, starting: false, at: at(900)),
        ], to: .focusMode)
        let report = await setup.importer.read()[.focusMode]
        #expect(report?.silentCount == 1)
        let focus = try await spans(setup.library, SpanRecord.focusKind)
        #expect(focus.count == 1)
        #expect(focus[0].identifier == mode)
        #expect(focus[0].startDate == at(0))
        #expect(focus[0].endDate == at(900))
        let value = try JSONDecoder().decode(FocusValue.self, from: Data(focus[0].value.utf8))
        #expect(value == FocusValue(semanticType: "Work", semanticModeIdentifier: "com.apple.focus.work", updateSource: "Local", updateReason: "UserAction"))
    }

    @Test func notificationsBecomeEvents() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([
            Fixture.notification(from: "com.apple.MobileSMS", identifier: "N1", at: at(5)),
            Fixture.notification(from: "com.apple.mobilemail", identifier: "N2", at: at(9)),
        ], to: .notificationUsage, device: phone)
        _ = await setup.importer.read()
        let notifications = try await events(setup.library, EventRecord.notificationKind)
        #expect(notifications.map(\.identifier) == ["N1", "N2"])
        #expect(notifications.map(\.date) == [at(5), at(9)])
        #expect(notifications[0].value == #"{"bundleID":"com.apple.MobileSMS","usageType":1}"#)
    }

    @Test func aMessageThatSeveralDevicesReportIsOneRow() async throws {
        let setup = try makeSetup()
        // Each device wrote the message when it heard of it, later than the message's own time.
        try setup.fixture.write([Fixture.interaction(message: "MESSAGE-1", at: at(0), writtenAt: at(2))], to: .messageHistory)
        try setup.fixture.write([Fixture.interaction(message: "MESSAGE-1", at: at(0), writtenAt: at(40))], to: .messageHistory, device: phone)
        try setup.fixture.write([
            Fixture.interaction(message: "MESSAGE-1", at: at(0), writtenAt: at(300)),
            Fixture.interaction(message: "MESSAGE-2", direction: 2, at: at(50)),
        ], to: .messageHistory, device: tablet)
        // Without the message's identifier, the hash of the content with the time says it is the same.
        try setup.fixture.write([Fixture.interaction(type: "INStartCallIntent", contentHash: 77, duration: 95, at: at(400))], to: .callHistory)
        try setup.fixture.write([Fixture.interaction(type: "INStartCallIntent", contentHash: 77, duration: 95, at: at(400.4))], to: .callHistory, device: phone)

        let reports = await setup.importer.read()
        #expect(reports[.messageHistory]?.recordCount == 4)
        #expect(reports[.messageHistory]?.rowCount == 2)
        #expect(reports[.messageHistory]?.joinedCount == 2)
        #expect(reports[.callHistory]?.rowCount == 1)
        #expect(reports[.callHistory]?.joinedCount == 1)

        let messages = try await events(setup.library, SpanRecord.interactionKind)
        #expect(messages.map(\.identifier) == ["message:MESSAGE-1", "message:MESSAGE-2"])
        #expect(messages.map(\.date) == [at(0), at(50)])
        let value = try JSONDecoder().decode(InteractionValue.self, from: Data(messages[0].value.utf8))
        #expect(value.type == "INSendMessageIntent")
        #expect(value.direction == "received")
        #expect(value.isGroup == false)
        #expect(value.entities.first { $0.role == "sender" }?.name == "Alex Example")
        #expect(value.entities.first { $0.role == "senderHandle" }?.identifier == "+15555550100")
        #expect(value.entities.first { $0.role == "senderHandle" }?.handleType == "phoneNumber")
        // Only the named fields of an entity are kept.
        #expect(!messages[0].value.contains("never kept"))
        #expect(try JSONDecoder().decode(InteractionValue.self, from: Data(messages[1].value.utf8)).direction == "sent")

        let calls = try await spans(setup.library, SpanRecord.interactionKind)
        #expect(calls.count == 1)
        #expect(calls[0].startDate == at(400))
        #expect(calls[0].endDate == at(495))

        // Each device that reported has its part in the row.
        let reported = try await setup.library.reportedDevices()
        #expect(reported.count == 3)
        #expect(reported.map(\.recordCount).sorted() == [2, 2, 2])
    }

    // MARK: Pass after pass

    @Test func aSecondPassStoresNothingAndALaterOneOnlyWhatIsNew() async throws {
        let setup = try makeSetup()
        var records = [
            Fixture.appInFocus("com.example.one", starting: true, at: at(0)),
            Fixture.appInFocus("com.example.one", starting: false, at: at(10)),
        ]
        try setup.fixture.write(records, to: .appInFocus, device: phone)
        try setup.fixture.write([Fixture.notification(from: "com.example.one", identifier: "N1", at: at(1))], to: .notificationUsage, device: phone)
        #expect(await setup.importer.read()[.appInFocus]?.recordCount == 2)
        let first = try await spans(setup.library, SpanRecord.appFocusKind)

        let second = await setup.importer.read()
        #expect(second.values.allSatisfy { $0.isEmpty })
        #expect(try await spans(setup.library, SpanRecord.appFocusKind) == first)

        // The system adds records to the newest file, and begins a new file in time.
        records.append(Fixture.appInFocus("com.example.two", starting: true, at: at(20)))
        try setup.fixture.write(records, to: .appInFocus, device: phone)
        try setup.fixture.write([Fixture.appInFocus("com.example.two", starting: false, at: at(30))], to: .appInFocus, device: phone, segment: "700000000000001")
        let third = await setup.importer.read()[.appInFocus]
        #expect(third?.recordCount == 2)
        #expect(third?.rowCount == 1)
        let focus = try await spans(setup.library, SpanRecord.appFocusKind)
        #expect(focus.map(\.identifier) == ["com.example.one", "com.example.two"])
        #expect(focus.map(\.endDate) == [at(10), at(30)])
        #expect(try await events(setup.library, EventRecord.notificationKind).count == 1)

        // Nothing is read twice even when the files' places are lost: a record that made a
        // row is known by its file and place.
        let again = try await setup.library.store(ImportBatch(
            source: BiomeStream.notificationUsage.source, folder: "remote/\(phone)", segment: "700000000000000", deviceID: focus[0].deviceID,
            recordCount: 1,
            records: [ImportBatch.Record(
                offset: 0, length: 60, fact: ImportedFact(change: .event(kind: EventRecord.notificationKind, identifier: "N1", value: "{}"), date: at(1))
            )]
        ), revision: setup.library.importRevision.current)
        #expect(again == ImportBatch.Outcome())
        #expect(try await events(setup.library, EventRecord.notificationKind).count == 1)
    }

    @Test func aRecordThatArrivesLateTakesItsPlaceInTime() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([
            Fixture.appInFocus("com.example.later", starting: true, at: at(500)),
            Fixture.appInFocus("com.example.later", starting: false, at: at(560)),
        ], to: .appInFocus, device: phone, segment: "700000000000005")
        _ = await setup.importer.read()
        // The device was out of reach, and the older file comes once it is back. The file is
        // older than the newest one read, and is read all the same: it was never read.
        try setup.fixture.write([
            Fixture.appInFocus("com.example.earlier", starting: true, at: at(100)),
            Fixture.appInFocus("com.example.between", starting: true, at: at(200)),
        ], to: .appInFocus, device: phone, segment: "700000000000001")
        #expect(await setup.importer.read()[.appInFocus]?.rowCount == 2)

        let focus = try await spans(setup.library, SpanRecord.appFocusKind)
        #expect(focus.map(\.identifier) == ["com.example.earlier", "com.example.between", "com.example.later"])
        #expect(focus.map(\.startDate) == [at(100), at(200), at(500)])
        // Each ends when the next began at the latest; the one whose end was reported keeps it.
        #expect(focus.map(\.endDate) == [at(200), at(500), at(560)])
        #expect(focus.map(\.resolution) == [100, 300, 0])
    }

    @Test func aRecordStillBeingWrittenWaits() async throws {
        let setup = try makeSetup()
        var records = [
            Fixture.notification(from: "com.example", identifier: "N1", at: at(0)),
            Fixture.notification(from: "com.example", identifier: "N2", at: at(1)),
        ]
        records[1].state = .writing
        try setup.fixture.write(records, to: .notificationUsage)
        #expect(await setup.importer.read()[.notificationUsage]?.recordCount == 1)
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["N1"])

        records[1].state = .written
        try setup.fixture.write(records, to: .notificationUsage)
        #expect(await setup.importer.read()[.notificationUsage]?.recordCount == 1)
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["N1", "N2"])
    }

    /// Every stream of more than one file: each full file ends with an entry that has no
    /// record, and the newest is being written.
    @Test func everyFileIsReadToItsEndWhileTheNewestGrows() async throws {
        let setup = try makeSetup()
        for (file, seconds) in [(0, 0.0), (1, 100)] {
            try setup.fixture.write([
                Fixture.appInFocus("com.example.\(file)", starting: true, at: at(seconds)),
                Fixture.appInFocus("com.example.\(file)", starting: false, at: at(seconds + 10)),
            ], to: .appInFocus, device: phone, segment: "70000000000000\(file)", isClosed: true)
        }
        var newest = [
            Fixture.appInFocus("com.example.2", starting: true, at: at(200)),
            Fixture.appInFocus("com.example.2", starting: false, at: at(210)),
        ]
        newest[1].state = .writing
        try setup.fixture.write(newest, to: .appInFocus, device: phone, segment: "700000000000002")

        let report = await setup.importer.read()[.appInFocus]
        #expect(report?.fault == nil)
        #expect(report?.segmentCount == 3)
        #expect(report?.recordCount == 5)
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).map(\.identifier) == ["com.example.0", "com.example.1", "com.example.2"])
        #expect(try await spans(setup.library, SpanRecord.unavailableKind).isEmpty)

        // The full files are not read again; the newest is read on once its record is written.
        newest[1].state = .written
        try setup.fixture.write(newest, to: .appInFocus, device: phone, segment: "700000000000002")
        let next = await setup.importer.read()[.appInFocus]
        #expect(next?.segmentCount == 1)
        #expect(next?.recordCount == 1)
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).map(\.endDate) == [at(10), at(110), at(210)])
    }

    @Test func prunedRecordsAreSkipped() async throws {
        let setup = try makeSetup()
        var pruned = Fixture.notification(from: "com.example", identifier: "N1", at: at(0))
        pruned.state = .removed
        // Zeroed in place without its state being changed.
        var zeroed = Fixture.notification(from: "com.example", identifier: "N2", at: at(1))
        zeroed.isIntact = false
        // Its writing was given up: later records came after it.
        var givenUp = Fixture.notification(from: "com.example", identifier: "N3", at: at(2))
        givenUp.state = .writing
        try setup.fixture.write([pruned, zeroed, givenUp, Fixture.notification(from: "com.example", identifier: "N4", at: at(3))], to: .notificationUsage)
        let report = await setup.importer.read()[.notificationUsage]
        #expect(report?.recordCount == 4)
        #expect(report?.prunedCount == 3)
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["N4"])
    }

    // MARK: A format that changed

    @Test func aRecordOfAnUnknownVersionStopsItsStreamUntilItReads() async throws {
        var setup = try makeSetup()
        let records = [
            Fixture.appInFocus("com.example.one", starting: true, at: at(0)),
            Fixture.appInFocus("com.example.two", starting: true, at: at(10), version: 11),
            Fixture.appInFocus("com.example.three", starting: true, at: at(20)),
        ]
        try setup.fixture.write(records, to: .appInFocus, device: phone)
        try setup.fixture.write([Fixture.notification(from: "com.example", at: at(1))], to: .notificationUsage, device: phone)

        let reports = await setup.importer.read()
        #expect(reports[.appInFocus]?.fault == "data version 11")
        #expect(reports[.appInFocus]?.recordCount == 1)
        // What came before the record is stored, and nothing of it or after it.
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).map(\.identifier) == ["com.example.one"])
        // The other streams are read.
        #expect(reports[.notificationUsage]?.fault == nil)
        #expect(try await events(setup.library, EventRecord.notificationKind).count == 1)
        // The library says that the stream is not available, on this Mac's row.
        var unavailable = try await spans(setup.library, SpanRecord.unavailableKind)
        #expect(unavailable.count == 1)
        #expect(unavailable[0].identifier == "Biome.App.InFocus")
        #expect(unavailable[0].endDate == nil)
        #expect(unavailable[0].value == #"{"detail":"data version 11","reason":"formatChanged"}"#)

        // The next pass finds the same, and writes nothing.
        #expect(await setup.importer.read()[.appInFocus]?.fault == "data version 11")
        #expect(try await spans(setup.library, SpanRecord.unavailableKind) == unavailable)
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).count == 1)

        // A build that knows the version reads on from the record. (Here the record is
        // written in the version this build knows, as a newer build would read it.)
        var known = records
        known[1] = Fixture.appInFocus("com.example.two", starting: true, at: at(10))
        try setup.fixture.write(known, to: .appInFocus, device: phone)
        setup.relaunch(as: mac)
        let report = await setup.importer.read()[.appInFocus]
        #expect(report?.fault == nil)
        #expect(report?.recordCount == 2)
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).map(\.identifier) == ["com.example.one", "com.example.two", "com.example.three"])
        unavailable = try await spans(setup.library, SpanRecord.unavailableKind)
        #expect(unavailable.count == 1)
        #expect(unavailable[0].endDate != nil)
    }

    @Test func aChangedStoreFieldOrDateStopsTheStreamWithNothingStored() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([Fixture.notification(from: "com.example", at: at(0))], to: .notificationUsage, storeVersion: 11)
        // A value the system has no name for today.
        try setup.fixture.write([Fixture.appInFocus("com.example", starting: true, at: at(0), type: 9)], to: .appInFocus, device: phone)
        // A needed field is missing.
        try setup.fixture.write([Fixture.Record(body: ProtobufWriter.message { $0.bool(2, true) }, dataVersion: 2, date: at(0))], to: .focusMode)
        // A date that is not in the unit it was: milliseconds, read as seconds.
        var body = ProtobufWriter()
        body.double(2, at(0).timeIntervalSinceReferenceDate * 1000)
        body.integer(3, 1)
        body.string(15, "com.example")
        try setup.fixture.write([Fixture.Record(body: body.data, dataVersion: 1, date: at(0))], to: .nowPlaying)
        // A body that is not a whole message.
        try setup.fixture.write([Fixture.Record(body: Data([0x0a, 0x40, 0x01]), dataVersion: 0, date: at(0))], to: .messageHistory)

        let reports = await setup.importer.read()
        #expect(reports[.notificationUsage]?.fault == "store version 11")
        #expect(reports[.appInFocus]?.fault == "type 9")
        #expect(reports[.focusMode]?.fault == "field 1 is missing")
        #expect(reports[.nowPlaying]?.fault == "a date far from the record's time")
        #expect(reports[.messageHistory]?.fault == "message cut short")
        #expect(reports.values.allSatisfy { $0.rowCount == 0 })
        #expect(try await setup.library.spans(from: Date(timeIntervalSince1970: 0), to: Date().addingTimeInterval(86_400))
            .allSatisfy { $0.kind == SpanRecord.unavailableKind })
        #expect(try await spans(setup.library, SpanRecord.unavailableKind).count == 5)
        #expect(try await setup.library.events(from: Date(timeIntervalSince1970: 0), to: Date()).isEmpty)
    }

    /// The same build finds the same in the same file: a stopped stream is read again once
    /// its file changed, or once the app started again.
    @Test func aStoppedStreamIsReadAgainWhenItsFileChangesOrTheAppStartsAgain() async throws {
        var setup = try makeSetup()
        var records = [
            Fixture.notification(from: "com.example", identifier: "N1", at: at(0)),
            Fixture.Record(body: Data([0x08, 0x01]), dataVersion: 7, date: at(1)),
        ]
        try setup.fixture.write(records, to: .notificationUsage, device: phone)
        #expect(await setup.importer.read()[.notificationUsage]?.fault == "data version 7")

        // The file's bytes after its header change, and the stream is not read again.
        records[1] = Fixture.notification(from: "com.example", identifier: "N2", at: at(1))
        try setup.fixture.write(records, to: .notificationUsage, device: phone)
        var report = await setup.importer.read()[.notificationUsage]
        #expect(report?.fault == "data version 7")
        #expect(report?.segmentCount == 0)
        // Once the app starts again it is.
        setup.relaunch(as: mac)
        report = await setup.importer.read()[.notificationUsage]
        #expect(report?.fault == nil)
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["N1", "N2"])

        // A record the system adds changes the header: the stream is read again in the same run.
        records.append(Fixture.Record(body: Data([0x08, 0x01]), dataVersion: 7, date: at(2)))
        try setup.fixture.write(records, to: .notificationUsage, device: phone)
        #expect(await setup.importer.read()[.notificationUsage]?.fault == "data version 7")
        records[2].state = .removed
        try setup.fixture.write(records, to: .notificationUsage, device: phone)
        report = await setup.importer.read()[.notificationUsage]
        #expect(report?.fault == nil)
        #expect(report?.prunedCount == 1)
        #expect(try await spans(setup.library, SpanRecord.unavailableKind).allSatisfy { $0.endDate != nil })
    }

    // MARK: What is left out

    @Test func exclusionsCutOpenReportsAndApplyAtTheTimeOfLateRecordsAcrossLaunches() async throws {
        var setup = try makeSetup()
        let app = "com.example.Notes"
        let first = startLog(setup.library, at: at(-1))
        await first.drain()
        try setup.fixture.write([Fixture.appInFocus(app, starting: true, at: at(5))], to: .appInFocus, device: phone)
        try setup.fixture.write([Fixture.nowPlaying("Open", state: 1, bundleID: app, at: at(8))], to: .nowPlaying)
        _ = await setup.importer.read()
        first.configure(isPaused: false, excludedBundleIDs: [app.lowercased()], at: at(20))
        await first.drain()
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).map(\.endDate) == [at(20)])
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(20)])
        #expect(try await setup.library.moment(at: at(20)).spans.isEmpty)
        await first.stop(at: at(30))

        let second = ActivityRecorder(library: setup.library, sources: [], device: mac, clock: TestClock()) { false }
        second.configure(isPaused: false, excludedBundleIDs: [app], at: at(50))
        second.start(at: at(50))
        second.configure(isPaused: false, excludedBundleIDs: [], at: at(60))
        await second.stop(at: at(80))
        setup.relaunch(as: mac)
        try setup.fixture.write([
            Fixture.notification(from: app, identifier: "before", at: at(19)),
            Fixture.notification(from: app, identifier: "start", at: at(20)),
            Fixture.notification(from: app, identifier: "between runs", at: at(40)),
            Fixture.notification(from: app, identifier: "during", at: at(59)),
            Fixture.notification(from: app, identifier: "end", at: at(60)),
        ], to: .notificationUsage, device: tablet)
        try setup.fixture.write([
            Fixture.nowPlaying("Before", state: 1, bundleID: app, storeIdentifier: "1", at: at(10)),
            Fixture.nowPlaying("During", state: 1, bundleID: app, storeIdentifier: "2", at: at(25)),
            Fixture.nowPlaying("After", state: 1, bundleID: app, storeIdentifier: "3", at: at(65)),
        ], to: .nowPlaying, device: tablet)
        try setup.fixture.write([
            Fixture.interaction(type: "INStartCallIntent", contentHash: 22, duration: 90, app: app, at: at(12)),
        ], to: .callHistory, device: phone)
        _ = await setup.importer.read()
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["before", "end"])
        let plays = try await spans(setup.library, SpanRecord.nowPlayingKind)
        #expect(plays.map(\.startDate) == [at(8), at(10), at(65)])
        #expect(plays.map(\.endDate) == [at(20), at(20), nil])
        #expect(try await spans(setup.library, SpanRecord.interactionKind).map(\.endDate) == [at(20)])
    }

    @Test func anActiveExclusionAlsoCoversReportsFromBeforeTheFirstRun() async throws {
        let setup = try makeSetup()
        let app = "com.example.Notes"
        let log = ActivityRecorder(library: setup.library, sources: [], device: mac, clock: TestClock()) { false }
        log.configure(isPaused: false, excludedBundleIDs: [app], at: at(20))
        log.start(at: at(20))
        await log.drain()
        try setup.fixture.write([Fixture.notification(from: app, identifier: "earlier", at: at(10))], to: .notificationUsage, device: tablet)
        let reports = await setup.importer.read()
        #expect(reports[.notificationUsage]?.excludedCount == 1)
        log.configure(isPaused: false, excludedBundleIDs: [], at: at(40))
        await log.stop(at: at(50))
        _ = await setup.importer.read()
        #expect(try await events(setup.library, EventRecord.notificationKind).isEmpty)
    }

    /// A state that names no app is of no excluded app.
    @Test func aStateThatNamesNoAppIsNotCutByAnExclusion() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(0))
        let peer = try await setup.library.deviceID(syncIdentifier: phone, platform: nil, systemBuild: nil)
        for (kind, source, value) in [
            (SpanRecord.appFocusKind, BiomeStream.appInFocus.source, "{}"),
            (SpanRecord.nowPlayingKind, BiomeStream.nowPlaying.source, #"{"bundleID":"  "}"#),
            (SpanRecord.focusKind, BiomeStream.focusMode.source, "{}")
        ] {
            try await setup.library.insert(SpanRecord(
                kind: kind, deviceID: peer, startDate: at(10), endDate: nil, resolution: 0,
                identifier: "original", value: value, source: source
            ))
        }
        log.configure(isPaused: false, excludedBundleIDs: ["com.example.notes"], at: at(30))
        await log.stop(at: at(40))
        _ = await setup.importer.read()
        for kind in [SpanRecord.appFocusKind, SpanRecord.nowPlayingKind, SpanRecord.focusKind] {
            #expect(try await spans(setup.library, kind).map(\.endDate) == [nil])
        }
        try setup.fixture.write([Fixture.appInFocus("com.example.mail", starting: true, at: at(20))], to: .appInFocus, device: phone)
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).map(\.endDate) == [at(20), nil])
    }

    @Test(arguments: ["com.example.notes", " \u{a0}COM.example.notes\n"])
    func aLateChangeCanShortenAStateCutByItsOwnExclusion(_ app: String) async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(0))
        log.configure(isPaused: false, excludedBundleIDs: ["com.example.Notes"], at: at(30))
        await log.stop(at: at(60))
        try setup.fixture.write([
            Fixture.appInFocus(app, starting: true, at: at(10)),
        ], to: .appInFocus, device: phone)
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).map(\.endDate) == [at(30)])

        try setup.fixture.write([
            Fixture.appInFocus("com.example.mail", starting: true, at: at(20)),
            Fixture.appInFocus(app, starting: false, at: at(40)),
        ], to: .appInFocus, device: phone, segment: "700000000000001")
        _ = await setup.importer.read()
        let focus = try await spans(setup.library, SpanRecord.appFocusKind)
        #expect(focus.map(\.startDate) == [at(10), at(20)])
        #expect(focus.map(\.endDate) == [at(20), nil])
    }

    @Test func reportsWaitForAnExclusionThatFailedToCommit() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(0))
        let importer = BiomeImporter(
            library: setup.library, recorder: log, store: setup.fixture.store, device: mac,
            isOn: { true }, cutoff: { nil }, now: { [now] in now }
        )
        await log.drain()
        try await setup.library.commit()
        let database = try SQLiteDatabase(url: setup.library.location.databaseURL)
        try database.execute("""
            CREATE TRIGGER refuse BEFORE INSERT ON span WHEN NEW.kind = '\(SpanRecord.exclusionKind)'
            BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END
            """)
        importer.configure(turnedOff: []) {
            log.configure(isPaused: false, excludedBundleIDs: ["com.example.private"], at: at(10))
            return log.submitted()
        }
        try setup.fixture.write([Fixture.notification(from: "com.example.private", at: at(15))], to: .notificationUsage, device: phone)
        #expect(await importer.read().isEmpty)
        #expect(try await setup.library.importedRecordCounts(source: BiomeStream.notificationUsage.source).isEmpty)
        try database.execute("DROP TRIGGER refuse")
        importer.configure(turnedOff: []) {
            log.configure(isPaused: false, excludedBundleIDs: [], at: at(20))
            return log.submitted()
        }
        let report = await importer.read()[.notificationUsage]
        #expect(report?.excludedCount == 1)
        #expect(try await events(setup.library, EventRecord.notificationKind).isEmpty)
        await log.stop(at: at(30))
    }

    @Test func anExclusionDuringAPauseCannotResumeAnEarlierPlay() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        await log.drain()
        try setup.fixture.write([Fixture.nowPlaying("Early", state: 1, at: at(1))], to: .nowPlaying)
        _ = await setup.importer.read()
        log.configure(isPaused: true, excludedBundleIDs: [], at: at(10))
        log.configure(isPaused: true, excludedBundleIDs: ["com.apple.Music"], at: at(20))
        log.configure(isPaused: true, excludedBundleIDs: [], at: at(30))
        log.configure(isPaused: false, excludedBundleIDs: [], at: at(40))
        await log.stop(at: at(50))
        try setup.fixture.write([
            Fixture.nowPlaying("Late", state: 1, storeIdentifier: "2", at: at(15)),
            Fixture.nowPlaying("Private", state: 1, storeIdentifier: "3", at: at(25)),
        ], to: .nowPlaying, segment: "700000000000001")
        _ = await setup.importer.read()
        let plays = try await spans(setup.library, SpanRecord.nowPlayingKind)
        #expect(plays.map(\.startDate) == [at(1)])
        #expect(plays.map(\.endDate) == [at(10)])
    }

    @Test func deletingOpenReportsNeedsNoFurtherMessageFromTheirDevice() async throws {
        let setup = try makeSetup()
        let app = "com.example.music"
        try setup.fixture.write([Fixture.appInFocus(app, starting: true, at: at(10))], to: .appInFocus, device: phone)
        try setup.fixture.write([Fixture.nowPlaying("Open", state: 1, bundleID: app, at: at(15))], to: .nowPlaying, device: phone)
        _ = await setup.importer.read()
        let deletion = await setup.library.deleteRecordings(ofApps: [app])
        try deletion.requireComplete()
        #expect(deletion.deleted.spans == 2)
        _ = await setup.importer.read()
        #expect(try await !setup.library.holdsRecordings(ofApps: [app]))
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).isEmpty)
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).isEmpty)
    }

    @Test func nothingIsStoredOfAnExcludedAppOrFromBeforeWhatIsKept() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        log.configure(isPaused: false, excludedBundleIDs: ["com.example.private"], at: at(0))
        await log.drain()
        setup.settings.cutoff = at(50)
        try setup.fixture.write([
            Fixture.nowPlaying("Kept", state: 1, bundleID: "com.example.music", storeIdentifier: "1", at: at(100)),
            Fixture.nowPlaying("Private", state: 1, bundleID: "com.example.private", storeIdentifier: "2", at: at(200)),
        ], to: .nowPlaying, device: phone)
        try setup.fixture.write([
            Fixture.notification(from: "com.example.private", at: at(100)),
            Fixture.notification(from: "com.example.old", identifier: "OLD", at: at(10)),
            Fixture.notification(from: "com.example.new", identifier: "NEW", at: at(60)),
        ], to: .notificationUsage, device: phone)
        let reports = await setup.importer.read()
        #expect(reports[.nowPlaying]?.excludedCount == 1)
        #expect(reports[.notificationUsage]?.excludedCount == 1)
        #expect(reports[.notificationUsage]?.tooOldCount == 1)
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["NEW"])
        // What the excluded app played is not stored, and what played before it ended then.
        let playing = try await spans(setup.library, SpanRecord.nowPlayingKind)
        #expect(playing.count == 1)
        #expect(playing[0].endDate == at(200))
        #expect(!playing[0].value.contains("Private"))
    }

    @Test func exclusionsCompareAppIdentifiersWithoutRewritingReportKeys() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(0))
        let app = "com.example.vault"
        log.configure(isPaused: false, excludedBundleIDs: [app], at: at(10))
        await log.drain()
        try setup.fixture.write([
            Fixture.interaction(message: "older", app: " COM.EXAMPLE.Vault ", at: at(2)),
            Fixture.interaction(message: "missing", app: nil, at: at(11)),
            Fixture.interaction(message: "blank", app: " \n\u{a0}", at: at(12)),
            Fixture.interaction(message: "catalyst", app: "\tmaccatalyst.COM.EXAMPLE.Vault", at: at(13)),
            Fixture.interaction(message: " allowed ", app: " com.example.unknown ", at: at(14))
        ], to: .messageHistory, device: phone)
        try setup.fixture.write([Fixture.focus(app, starting: true, at: at(12))], to: .focusMode, device: phone)
        let reports = await setup.importer.read()
        #expect(reports[.messageHistory]?.excludedCount == 2)
        let messages = try await events(setup.library, SpanRecord.interactionKind)
        #expect(messages.map(\.identifier) == ["message:missing", "message:blank", "message: allowed "])
        #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.identifier) == [app])
        // An identifier is stored without the white space around it, as the library's queries compare it.
        #expect(messages.compactMap { try? JSONDecoder().decode(InteractionValue.self, from: Data($0.value.utf8)).bundleID } == ["com.example.unknown"])

        log.configure(isPaused: false, excludedBundleIDs: [], at: at(20))
        await log.stop(at: at(30))
        try setup.fixture.write([
            Fixture.notification(from: " \(app)", identifier: "before", at: at(9)),
            Fixture.notification(from: " \(app)\t", identifier: "start", at: at(10)),
            Fixture.notification(from: "", identifier: "empty", at: at(15)),
            Fixture.notification(from: "\u{a0}", identifier: "blank", at: at(19)),
            Fixture.notification(from: " \(app)", identifier: "end", at: at(20))
        ], to: .notificationUsage, device: tablet)
        let late = await setup.importer.read()
        #expect(late[.notificationUsage]?.excludedCount == 1)
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["before", "empty", "blank", "end"])
    }

    /// An excluded app is left out under its identifiers on every platform, in any letter
    /// case. A message that names no app is of no excluded app and is kept.
    @Test func anExcludedAppIsLeftOutUnderItsIdentifiersOnEveryPlatform() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([Fixture.interaction(message: "UNNAMED-BEFORE", app: nil, at: at(0))], to: .messageHistory, device: phone)
        _ = await setup.importer.read()
        let log = ActivityRecorder(
            library: setup.library, sources: [], device: mac,
            counterparts: { $0 == "com.example.Chat" ? ["com.example.chat-ios"] : [] }, clock: TestClock(), displaysAreAsleep: { false }
        )
        log.configure(isPaused: false, excludedBundleIDs: ["com.example.Chat", "maccatalyst.com.example.notes"], at: at(0))
        log.start(at: at(0))
        await log.drain()
        try setup.fixture.write([
            Fixture.interaction(message: "UNNAMED-BEFORE", app: nil, at: at(0)),
            Fixture.interaction(message: "COUNTERPART", app: "COM.EXAMPLE.CHAT-IOS", at: at(10)),
            Fixture.interaction(message: "UNNAMED", app: nil, at: at(20)),
            Fixture.interaction(message: "KEPT", at: at(30)),
        ], to: .messageHistory, device: tablet)
        try setup.fixture.write([
            Fixture.appInFocus("com.example.notes", starting: true, at: at(40)),
            Fixture.appInFocus("com.example.other", starting: true, at: at(50)),
        ], to: .appInFocus, device: tablet)
        let reports = await setup.importer.read()
        #expect(reports[.messageHistory]?.excludedCount == 1)
        #expect(reports[.appInFocus]?.excludedCount == 1)
        #expect(try await events(setup.library, SpanRecord.interactionKind).map(\.identifier) == ["message:UNNAMED-BEFORE", "message:UNNAMED", "message:KEPT"])
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).map(\.identifier) == ["com.example.other"])
    }

    @Test func whatWasDeletedIsNotReadAgain() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "N1", at: at(0))], to: .notificationUsage, device: phone)
        _ = await setup.importer.read()
        try await setup.library.deleteAll().requireComplete()
        #expect(try await events(setup.library, EventRecord.notificationKind).isEmpty)
        // A device that was out of reach brings a record from before the deletion.
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "N0", at: at(-100))], to: .notificationUsage, device: tablet)
        let report = await setup.importer.read()[.notificationUsage]
        #expect(report?.recordCount == 1)
        #expect(report?.deletedCount == 1)
        #expect(try await events(setup.library, EventRecord.notificationKind).isEmpty)
    }

    @Test func whatTheRetentionDeletedIsNotReadAgainOnceItIsLonger() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "N1", at: at(0))], to: .notificationUsage, device: phone)
        _ = await setup.importer.read()
        try await setup.library.purge(before: at(100)).requireComplete()
        #expect(try await events(setup.library, EventRecord.notificationKind).isEmpty)
        // The user keeps recordings longer now, and a device brings a record of the deleted time.
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "N0", at: at(50))], to: .notificationUsage, device: tablet)
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "N2", at: at(150))], to: .notificationUsage, device: tablet, segment: "700000000000001")
        let report = await setup.importer.read()[.notificationUsage]
        #expect(report?.deletedCount == 1)
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["N2"])
    }

    /// Devices report late of a stretch that the user deleted. An event in it is not stored, and
    /// a state from before it is kept outside it alone. A state that began in it is not stored,
    /// and ends the one before it.
    @Test func whatIsReportedLateOfADeletedStretchStaysOut() async throws {
        let setup = try makeSetup()
        _ = try #require(try await setup.library.requestDeletion(from: at(100), to: at(200)))
        for deletion in try await setup.library.runDeletions().values { try deletion.requireComplete() }
        try setup.fixture.write([99, 100, 199, 200].map {
            Fixture.notification(from: "com.example", identifier: "N\($0)", at: at(TimeInterval($0)))
        }, to: .notificationUsage, device: phone)
        try setup.fixture.write([
            Fixture.appInFocus("com.example.across", starting: true, at: at(50)),
            Fixture.appInFocus("com.example.across", starting: false, at: at(250)),
        ], to: .appInFocus, device: phone)
        try setup.fixture.write([
            Fixture.appInFocus("com.example.before", starting: true, at: at(50)),
            Fixture.appInFocus("com.example.inside", starting: true, at: at(150)),
            Fixture.appInFocus("com.example.after", starting: true, at: at(300)),
        ], to: .appInFocus, device: tablet)
        let reports = await setup.importer.read()
        #expect(reports[.notificationUsage]?.deletedCount == 2)
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["N99", "N200"])
        let apps = try await spans(setup.library, SpanRecord.appFocusKind)
        func stretches(_ app: String) -> [[Date?]] { apps.filter { $0.identifier == app }.map { [$0.startDate, $0.endDate] } }
        #expect(stretches("com.example.across") == [[at(50), at(100)], [at(200), at(250)]])
        #expect(stretches("com.example.before") == [[at(50), at(100)]])
        #expect(stretches("com.example.inside").isEmpty)
        #expect(stretches("com.example.after") == [[at(300), nil]])
    }

    /// Two stretches that meet: what is between the parts of one report is no report of its own.
    @Test(arguments: [
        ([[100, 200], [200, 300]], [[50, 100], [300, nil]]), ([[100, 200], [0, 100]], []), ([[100, 200], [150, 400]], [[50, 100], [400, nil]]),
    ] as [([[TimeInterval]], [[TimeInterval?]])]) func aReportCutTwiceStaysOneReport(stretches: [[TimeInterval]], left: [[TimeInterval?]]) async throws {
        let setup = try makeSetup()
        try setup.fixture.write([Fixture.appInFocus("com.example.across", starting: true, at: at(50))], to: .appInFocus, device: phone)
        _ = await setup.importer.read()
        for stretch in stretches {
            _ = try #require(try await setup.library.requestDeletion(from: at(stretch[0]), to: at(stretch[1])))
            for deletion in try await setup.library.runDeletions().values { try deletion.requireComplete() }
        }
        _ = await setup.importer.read()
        let apps = try await spans(setup.library, SpanRecord.appFocusKind).sorted { $0.startDate < $1.startDate }
        #expect(apps.map { [$0.startDate, $0.endDate] } == left.map { $0.map { $0.map(at) } })
    }

    /// The parts of a report go together. The number of one can go to a part of another state
    /// that is cut in the same turn, and that part stays.
    @Test func aNumberUsedAgainKeepsTheStateThatHasIt() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([
            Fixture.appInFocus("com.example.call", starting: true, at: at(50)), Fixture.appInFocus("com.example.call", starting: false, at: at(300)),
        ], to: .appInFocus, device: phone)
        _ = await setup.importer.read()
        let deviceID = try await setup.library.deviceID(identifier: mac.identifier, model: mac.model)
        try await setup.library.insert(SpanRecord(
            kind: "test", deviceID: deviceID, startDate: at(10), endDate: at(400), resolution: 0, identifier: nil, value: "{}", source: "test"
        ))
        for stretch in [[100.0, 200], [40, 350]] {
            _ = try #require(try await setup.library.requestDeletion(from: at(stretch[0]), to: at(stretch[1])))
            for deletion in try await setup.library.runDeletions().values { try deletion.requireComplete() }
        }
        #expect(try await spans(setup.library, SpanRecord.appFocusKind).isEmpty)
        let kept = try await spans(setup.library, "test").sorted { $0.startDate < $1.startDate }
        #expect(kept.map { [$0.startDate, $0.endDate] } == [[at(10), at(40)], [at(350), at(400)]])
    }

    /// A source was off for a while in a pause, which ended what it told of. Deleting that while
    /// does not bring the state back after the pause.
    @Test func aSourceThatWasOffInAPauseStaysToldAfterADeletion() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        await log.drain()
        try setup.fixture.write([Fixture.nowPlaying("Before", state: 1, at: at(0))], to: .nowPlaying)
        _ = await setup.importer.read()
        log.configure(isPaused: true, excludedBundleIDs: [], at: at(20))
        log.configure(isPaused: true, excludedBundleIDs: [], turnedOff: [.nowPlaying], at: at(30))
        log.configure(isPaused: true, excludedBundleIDs: [], at: at(40))
        await log.drain()
        _ = try #require(try await setup.library.requestDeletion(from: at(28), to: at(42)))
        for deletion in try await setup.library.runDeletions().values { try deletion.requireComplete() }
        log.configure(isPaused: false, excludedBundleIDs: [], at: at(50))
        await log.stop(at: at(60))
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.endDate) == [at(20)])
    }

    /// The report of a change in the stretch comes late. What began as the stretch ended stays.
    @Test func aLateChangeLeavesWhatBeganAtTheEndOfTheStretch() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([
            Fixture.appInFocus("com.example.before", starting: true, at: at(50)), Fixture.appInFocus("com.example.after", starting: true, at: at(200)),
        ], to: .appInFocus, device: phone)
        _ = await setup.importer.read()
        _ = try #require(try await setup.library.requestDeletion(from: at(100), to: at(200)))
        for deletion in try await setup.library.runDeletions().values { try deletion.requireComplete() }
        try setup.fixture.write([
            Fixture.appInFocus("com.example.before", starting: true, at: at(50)), Fixture.appInFocus("com.example.after", starting: true, at: at(200)),
            Fixture.appInFocus("com.example.inside", starting: true, at: at(150)),
        ], to: .appInFocus, device: phone)
        _ = await setup.importer.read()
        let apps = try await spans(setup.library, SpanRecord.appFocusKind).sorted { $0.startDate < $1.startDate }
        #expect(apps.map(\.identifier) == ["com.example.before", "com.example.after"])
        #expect(apps.map { [$0.startDate, $0.endDate] } == [[at(50), at(100)], [at(200), nil]])
    }

    /// Part of a pause is deleted while the pause goes on. A state from before it goes on after it.
    @Test func aStateGoesOnAfterAPauseOfWhichAPartWasDeleted() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        await log.drain()
        try setup.fixture.write([Fixture.focus("work", starting: true, at: at(0))], to: .focusMode, device: phone)
        _ = await setup.importer.read()
        log.configure(isPaused: true, excludedBundleIDs: [], at: at(30))
        await log.drain()
        _ = try #require(try await setup.library.requestDeletion(from: at(35), to: at(40)))
        for deletion in try await setup.library.runDeletions().values { try deletion.requireComplete() }
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.focusKind).map { [$0.startDate, $0.endDate] } == [[at(0), at(30)]])
        log.configure(isPaused: false, excludedBundleIDs: [], at: at(50))
        await log.drain()
        _ = await setup.importer.read()
        let states = try await spans(setup.library, SpanRecord.focusKind).sorted { $0.startDate < $1.startDate }
        #expect(states.map { [$0.startDate, $0.endDate] } == [[at(0), at(30)], [at(50), nil]])
        await log.stop(at: at(60))
    }

    @Test func anExcludedAppInFrontEndsTheAppBeforeItAtTheLatest() async throws {
        let setup = try makeSetup()
        let log = startLog(setup.library, at: at(-1))
        log.configure(isPaused: false, excludedBundleIDs: ["com.example.private"], at: at(0))
        await log.drain()
        try setup.fixture.write([
            Fixture.appInFocus("com.example.one", starting: true, at: at(0)),
            Fixture.appInFocus("com.example.private", starting: true, at: at(40)),
        ], to: .appInFocus, device: phone)
        _ = await setup.importer.read()
        let focus = try await spans(setup.library, SpanRecord.appFocusKind)
        #expect(focus.map(\.identifier) == ["com.example.one"])
        #expect(focus.map(\.endDate) == [at(40)])
        #expect(focus.map(\.resolution) == [40])
    }

    @Test func aFileLeftPartlyReadIsReadOnAfterANewerOneBegan() async throws {
        var setup = try makeSetup()
        var records = [
            Fixture.notification(from: "com.example", identifier: "N1", at: at(0)),
            Fixture.Record(body: Data([0x08, 0x01]), dataVersion: 7, date: at(1)),
        ]
        try setup.fixture.write(records, to: .notificationUsage, device: phone)
        #expect(await setup.importer.read()[.notificationUsage]?.fault == "data version 7")
        // A build that reads the record comes after the system began another file.
        records[1] = Fixture.notification(from: "com.example", identifier: "N2", at: at(1))
        try setup.fixture.write(records, to: .notificationUsage, device: phone)
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "N3", at: at(2))], to: .notificationUsage, device: phone, segment: "700000000000001")
        setup.relaunch(as: mac)
        #expect(await setup.importer.read()[.notificationUsage]?.fault == nil)
        #expect(try await events(setup.library, EventRecord.notificationKind).map(\.identifier) == ["N1", "N2", "N3"])
    }

    @Test func agentsAreToldTheDeviceOfWhatWasReportedByItsIdentifier() async throws {
        let setup = try makeSetup()
        try setup.fixture.writePeers([.init(identifier: phone, platform: 2, build: "24C65", messagingIdentifier: "PHONE-IDS")])
        try setup.fixture.write([Fixture.appInFocus("com.example.one", starting: true, at: at(0))], to: .appInFocus, device: phone)
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "N1", at: at(1))], to: .notificationUsage, device: phone)
        _ = await setup.importer.read()
        let tools = AgentTools(
            library: setup.library, spelling: .none, people: PeopleDirectory(library: setup.library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil, pictureSearch: nil, reranker: nil,
            imageProvider: FrameImageProvider(location: setup.library.location, clock: TestClock()), exclusions: AgentExclusions()
        )
        let timeline = try await tools.timeline(["from": .string(AgentTools.format(at(-10))), "to": .string(AgentTools.format(at(10))), "include": ["states", "events"]])
        let items = timeline["items"]?.array ?? []
        #expect(items.count == 2)
        for item in items {
            #expect(item["device"]?["identifier"] == "PHONE-IDS")
            #expect(item["device"]?["identifierScope"] == "account")
            #expect(item["device"]?["aliases"]?.array?.first?["syncIdentifier"] == .string(phone))
            #expect(item["device"]?["platform"] == "iPhone")
            #expect(item["source"]?.string?.hasPrefix("Biome.") == true)
        }
        let devices = try await tools.devices()["devices"]?.array ?? []
        let reported = try #require(devices.first { $0["identifier"] == "PHONE-IDS" })
        #expect(reported["apps"] == ["com.example.one"])
        #expect(reported["first"] == .string(AgentTools.format(at(0))))
        // This Mac is listed by its hardware identifier.
        #expect(devices.contains { $0["identifier"] == .string(mac.identifier) })
    }

    /// What an agent is told of a device comes from the reports of apps that are not excluded
    /// alone: its first and last moment, its count and its apps. A device all of whose reports
    /// are of excluded apps is listed without them.
    @Test func agentsAreToldOfADeviceWithoutTheReportsOfExcludedApps() async throws {
        let setup = try makeSetup()
        try setup.fixture.writePeers([
            .init(identifier: phone, platform: 2, build: "24C65", messagingIdentifier: "PHONE-IDS"),
            .init(identifier: tablet, platform: 3, build: "24C65", messagingIdentifier: "TABLET-IDS"),
        ])
        try setup.fixture.write([
            Fixture.appInFocus("com.example.one", starting: true, at: at(0)),
            Fixture.appInFocus("com.example.hidden", starting: true, at: at(90)),
        ], to: .appInFocus, device: phone)
        try setup.fixture.write([
            Fixture.notification(from: "com.example.one", identifier: "N1", at: at(1)),
            Fixture.notification(from: "com.example.hidden", identifier: "N2", at: at(100)),
        ], to: .notificationUsage, device: phone)
        try setup.fixture.write([Fixture.notification(from: "com.example.hidden", identifier: "N3", at: at(2))], to: .notificationUsage, device: tablet)
        _ = await setup.importer.read()
        let exclusions = AgentExclusions()
        let tools = AgentTools(
            library: setup.library, spelling: .none, people: PeopleDirectory(library: setup.library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil, pictureSearch: nil, reranker: nil,
            imageProvider: FrameImageProvider(location: setup.library.location, clock: TestClock()), exclusions: exclusions
        )
        func device(_ identifier: String) async throws -> JSONValue {
            try #require(try await tools.devices()["devices"]?.array?.first { $0["identifier"] == .string(identifier) })
        }

        let everything = try await device("PHONE-IDS")
        #expect(everything["apps"] == ["com.example.hidden", "com.example.one"] || everything["apps"] == ["com.example.one", "com.example.hidden"])
        #expect(everything["last"] == .string(AgentTools.format(at(100))))
        #expect(everything["reportedRecords"] == .integer(4))
        #expect(try await device("TABLET-IDS")["reportedRecords"] == .integer(1))

        // The list of excluded apps holds another letter case than the reports.
        exclusions.set(["COM.Example.Hidden"])
        let allowed = try await device("PHONE-IDS")
        #expect(allowed["apps"] == ["com.example.one"])
        #expect(allowed["first"] == .string(AgentTools.format(at(0))))
        #expect(allowed["last"] != everything["last"])
        #expect(allowed["reportedRecords"] == .integer(2))
        let onlyExcluded = try await device("TABLET-IDS")
        #expect(onlyExcluded["first"] == nil && onlyExcluded["last"] == nil && onlyExcluded["reportedRecords"] == nil && onlyExcluded["apps"] == nil)

        exclusions.set([])
        #expect(try await device("PHONE-IDS") == everything)
    }

    /// An agent that excludes an app is told of the devices what a library that never recorded
    /// the app tells: each device the system lists, also one whose only reports were of that app.
    @Test func agentsAreToldOfTheDevicesThatALibraryWithoutTheAppKnows() async throws {
        func devices(excludingAtImport: Bool) async throws -> [JSONValue] {
            let setup = try makeSetup()
            let log = ActivityRecorder(library: setup.library, sources: [], device: mac, clock: TestClock()) { false }
            if excludingAtImport {
                log.configure(isPaused: false, excludedBundleIDs: ["com.example.hidden"], at: at(-10))
                log.start(at: at(-10))
                await log.drain()
            }
            try setup.fixture.writePeers([
                .init(identifier: phone, platform: 2, build: "24C65", messagingIdentifier: "PHONE-IDS"),
                .init(identifier: tablet, platform: 3, build: "24C65", messagingIdentifier: "TABLET-IDS"),
            ])
            try setup.fixture.write([
                Fixture.appInFocus("com.example.one", starting: true, at: at(0)),
                Fixture.appInFocus("com.example.hidden", starting: true, at: at(90)),
            ], to: .appInFocus, device: phone)
            try setup.fixture.write([
                Fixture.notification(from: "com.example.one", identifier: "N1", at: at(1)),
                Fixture.notification(from: "com.example.hidden", identifier: "N2", at: at(100)),
            ], to: .notificationUsage, device: phone)
            try setup.fixture.write([Fixture.notification(from: "com.example.hidden", identifier: "N3", at: at(2))], to: .notificationUsage, device: tablet)
            _ = await setup.importer.read()
            let exclusions = AgentExclusions()
            exclusions.set(excludingAtImport ? [] : ["com.example.hidden"])
            let tools = AgentTools(
                library: setup.library, spelling: .none, people: PeopleDirectory(library: setup.library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
                pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: setup.library.location, clock: TestClock()), exclusions: exclusions
            )
            let devices = try #require(try await tools.devices()["devices"]?.array)
            return devices.sorted { String(decoding: $0.encoded(), as: UTF8.self) < String(decoding: $1.encoded(), as: UTF8.self) }
        }
        let never = try await devices(excludingAtImport: true)
        #expect(never.contains { $0["identifier"] == "TABLET-IDS" })
        #expect(try await devices(excludingAtImport: false) == never)
    }

    /// Two Macs of one account, each with its own library and its own table of devices: a
    /// device is one row per messaging identifier in each, whatever sync identifiers it had;
    /// a folder with no row in the table is a device of its own until a row joins it; and each
    /// Mac's own sync identifier is an alias of its hardware row, which is how the other Mac's
    /// library names it.
    @Test func eachMacHoldsOneDevicePerMessagingIdentifier() async throws {
        let folder = TemporaryFolder.current.appending(path: "TwoMacs-\(UUID().uuidString)")
        let first = DeviceIdentity(identifier: "MAC-A-HARDWARE", model: "Mac16,6")
        let second = DeviceIdentity(identifier: "MAC-B-HARDWARE", model: "Mac17,9")
        // The tables of both Macs. The phone was restored: it has an old and a new sync
        // identifier under one messaging identifier. A Mac's own row has no messaging identifier.
        let tables: [(DeviceIdentity, [Fixture.Peer])] = [
            (first, [
                .init(identifier: "SYNC-A", isThisDevice: true, platform: 4, build: "26A100"),
                .init(identifier: "SYNC-B", platform: 3, build: "26A100", messagingIdentifier: "IDS-B"),
                .init(identifier: "PHONE-OLD", platform: 2, build: "23A100", messagingIdentifier: "IDS-PHONE", lastSync: at(-86_400)),
                .init(identifier: "PHONE-NEW", platform: 2, build: "24A100", messagingIdentifier: "IDS-PHONE", lastSync: at(0)),
            ]),
            (second, [
                .init(identifier: "SYNC-B", isThisDevice: true, platform: 3, build: "26A100"),
                .init(identifier: "SYNC-A", platform: 4, build: "26A100", messagingIdentifier: "IDS-A"),
                .init(identifier: "PHONE-NEW", platform: 2, build: "24A100", messagingIdentifier: "IDS-PHONE", lastSync: at(0)),
            ]),
        ]
        var libraries: [Library] = []
        for (index, (device, peers)) in tables.enumerated() {
            let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library-\(index)")), device: device)
            let fixture = Fixture(directory: folder.appending(path: "Biome-\(index)"))
            // A folder that no row of the table names comes first: the old phone's.
            try fixture.write([Fixture.appInFocus("com.example.old", starting: true, at: at(-86_400))], to: .appInFocus, device: "PHONE-OLD")
            let importer = BiomeImporter(library: library, recorder: ReadyImportLog(), store: fixture.store, device: device, isOn: { true }, cutoff: { nil }, now: { [now] in now })
            _ = await importer.read()
            try fixture.writePeers(peers)
            try fixture.write([Fixture.appInFocus("com.example.new", starting: true, at: at(0))], to: .appInFocus, device: "PHONE-NEW")
            _ = await importer.read()
            libraries.append(library)
        }
        let a = try await libraries[0].devices()
        let b = try await libraries[1].devices()
        for devices in [a, b] {
            let messaging = devices.compactMap(\.messagingIdentifier)
            #expect(messaging.count == Set(messaging).count)
            let phone = try #require(devices.first { $0.messagingIdentifier == "IDS-PHONE" })
            #expect(phone.syncIdentifier == "PHONE-NEW")
            #expect(phone.platform == "iPhone")
        }
        #expect(Set(try #require(a.first { $0.messagingIdentifier == "IDS-PHONE" }).aliases.map(\.syncIdentifier)) == ["PHONE-OLD", "PHONE-NEW"])
        // What the old folder reported is the phone's in the first library, which learnt it.
        let phoneA = try #require(a.first { $0.messagingIdentifier == "IDS-PHONE" })
        #expect(try await libraries[0].reportedDevices().first { $0.device.id == phoneA.id }?.recordCount == 2)
        // Each Mac's own sync identifier is an alias of its hardware row, which the other
        // Mac's library holds with a messaging identifier.
        let macA = try #require(a.first { $0.identifier == first.identifier })
        #expect(macA.aliases.map(\.syncIdentifier) == ["SYNC-A"])
        #expect(b.first { $0.syncIdentifier == "SYNC-A" }?.messagingIdentifier == "IDS-A")
        #expect(a.first { $0.syncIdentifier == "SYNC-B" }?.messagingIdentifier == "IDS-B")
    }

    @Test func nothingIsReadWhileTheStoreIsNotToBeRead() async throws {
        let setup = try makeSetup()
        setup.settings.isOn = false
        try setup.fixture.write([Fixture.notification(from: "com.example", at: at(0))], to: .notificationUsage)
        #expect(await setup.importer.read().isEmpty)
        #expect(try await setup.library.devices().allSatisfy { $0.syncIdentifier == nil })
        setup.settings.isOn = true
        #expect(await setup.importer.read()[.notificationUsage]?.rowCount == 1)
    }

    @Test func theLogsOwnOpenSpansAreClosedAtLaunchAndReportedOnesAreNot() async throws {
        let setup = try makeSetup()
        try setup.fixture.write([Fixture.nowPlaying("On the Mac", state: 1, at: at(0))], to: .nowPlaying)
        _ = await setup.importer.read()
        let deviceID = try await setup.library.deviceID(identifier: mac.identifier, model: mac.model)
        try await setup.library.resumeActivity(at: Date(), deviceID: deviceID, isPaused: false, source: "ActivityRecorder", application: .current)
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).map(\.endDate) == [nil])
    }

    // MARK: Pauses

    /// Stores a stretch in which the log was not written on this Mac, as the log stores it.
    @discardableResult
    private func notRecording(_ library: Library, from start: Date, to end: Date?, reason: String) async throws -> Int64 {
        let deviceID = try await library.deviceID(identifier: mac.identifier, model: mac.model)
        return try await library.insert(SpanRecord(
            kind: SpanRecord.unavailableKind, deviceID: deviceID, startDate: start, endDate: end, resolution: 0,
            identifier: ActivityRecorder.logIdentifier, value: #"{"reason":"\#(reason)"}"#, source: "ActivityRecorder"
        ))
    }

    @Test func upgradingRestoresTheOriginOfEachUnambiguousContinuation() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PausedOrigins-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "appExclusionIntervals", device: mac)
            let id = try #require(try database.query("SELECT id FROM device WHERE identifier = ?", [mac.identifier]) { $0.integer(0) }.first)
            try database.run(
                "INSERT INTO importSegment (id, source, folder, name, deviceID, recordCount) VALUES (1, ?, 'local', '1', ?, 1)",
                BiomeStream.focusMode.source, id
            )
            for (i, start) in [20.0, 30, 40, 50, 60].enumerated() {
                let paused = !i.isMultiple(of: 2)
                try database.run(
                    """
                    INSERT INTO span (id, kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                    VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, randomblob(16))
                    """,
                    i + 1, paused ? SpanRecord.unavailableKind : SpanRecord.focusKind, id, at(start), at(start + 10),
                    paused ? ActivityRecorder.logIdentifier : "Focus", paused ? #"{"reason":"paused"}"# : "{}",
                    paused ? "ActivityRecorder" : BiomeStream.focusMode.source
                )
            }
            try database.run("INSERT INTO importOrigin (segmentID, offset, length, spanID) VALUES (1, 10, 20, 1)")
        }
        let library = try Library(location: location, device: mac)
        let report = try #require(try await library.reportedDevices().first)
        #expect(report.interval == DateInterval(start: at(20), end: at(70)))
        #expect(report.recordCount == 1)
        let database = try SQLiteDatabase.beside(library)
        #expect(try database.query("SELECT spanID FROM importOrigin ORDER BY spanID") { $0.integer(0) } == [1, 3, 5])
        try database.execute("PRAGMA foreign_keys = ON; DELETE FROM span WHERE id = 1")
        #expect(try database.query("SELECT spanID FROM importOrigin ORDER BY spanID") { $0.integer(0) } == [3, 5])
        #expect(try await library.reportedDevices().first?.interval == DateInterval(start: at(40), end: at(70)))
    }

    @Test func aLateEndInARemovedIntervalDropsLaterPiecesWithoutExtendingTheFirst() async throws {
        let setup = try makeSetup()
        let mode = "5A5A5A5A-0000-0000-0000-000000000001"
        let begin = Fixture.focus(mode, starting: true, at: at(20))
        try setup.fixture.write([begin], to: .focusMode)
        _ = await setup.importer.read()
        try await setup.library.commit()
        let id = try #require(try await spans(setup.library, SpanRecord.focusKind).first?.id)
        let database = try SQLiteDatabase.beside(setup.library)
        let ids = try Library.replaceImportedSpan(id, with: [(at(20), at(30), 0), (at(40), nil, 0)], in: database)
        #expect(ids.count == 2)
        try setup.fixture.write([begin, Fixture.focus(mode, starting: false, at: at(35))], to: .focusMode)
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.endDate) == [at(30)])
    }

    @Test func aPassInterruptedAfterItsFirstBatchLeavesNothingOpenInsideAPause() async throws {
        let setup = try makeSetup()
        let library = setup.library
        let id = try await library.deviceID(identifier: mac.identifier, model: mac.model)
        let pause = try await notRecording(library, from: at(30), to: nil, reason: ActivityRecorder.pausedReason)
        let fact = ImportedFact(
            change: .begin(kind: SpanRecord.focusKind, identifier: "mode", value: "{}", endsOthersExactly: true),
            date: at(20)
        )
        let batch = ImportBatch(
            source: BiomeStream.focusMode.source, folder: "local", segment: "1", deviceID: id, recordCount: 1,
            records: [.init(offset: 0, length: 1, fact: fact)], pauses: try await library.recordingPauses(deviceID: id)
        )
        _ = try await library.store(batch, revision: library.importRevision.current)
        #expect(try await spans(library, SpanRecord.focusKind).map(\.endDate) == [at(30)])
        try await library.endSpan(id: pause, at: at(40), resolution: 0)
        _ = await setup.importer.read()
        #expect(try await spans(library, SpanRecord.focusKind).map(\.endDate) == [at(30), nil])
    }

    @Test func extendingAPausePreservesAStateThatHadBeenCutAtTheCheckpoint() async throws {
        let setup = try makeSetup()
        let id = try await setup.library.deviceID(identifier: mac.identifier, model: mac.model)
        try await notRecording(setup.library, from: at(30), to: at(40), reason: ActivityRecorder.pausedReason)
        try setup.fixture.write([Fixture.focus("5A5A5A5A-0000-0000-0000-000000000001", starting: true, at: at(20))], to: .focusMode)
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.startDate) == [at(20), at(40)])
        try await setup.library.setActivityCheckpoint(ActivityCheckpoint(date: at(40), resolution: 10))
        try await setup.library.resumeActivity(at: at(65), deviceID: id, isPaused: true, source: "ActivityRecorder", application: .current)
        #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.endDate) == [at(30)])
        try await notRecording(setup.library, from: at(65), to: at(80), reason: ActivityRecorder.pausedReason)
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.startDate) == [at(20), at(80)])
    }

    @Test func aCallThatCrossesAnOngoingPauseWaitsForItsEnd() async throws {
        let setup = try makeSetup()
        let pause = try await notRecording(setup.library, from: at(30), to: nil, reason: ActivityRecorder.pausedReason)
        try setup.fixture.write([
            Fixture.interaction(type: "INStartCallIntent", contentHash: 1, duration: 10, at: at(20)),
            Fixture.interaction(type: "INStartCallIntent", contentHash: 2, duration: 15, at: at(20)),
        ], to: .callHistory)
        let first = await setup.importer.read()
        #expect(first[.callHistory]?.recordCount == 1)
        #expect(try await spans(setup.library, SpanRecord.interactionKind).map(\.endDate) == [at(30)])
        try await setup.library.endSpan(id: pause, at: at(40), resolution: 0)
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.interactionKind).map(\.endDate) == [at(30), at(30)])
    }

    @Test func resumingAPauseAfterACrashAlsoCutsTheRecoveredTime() async throws {
        let setup = try makeSetup()
        let id = try await setup.library.deviceID(identifier: mac.identifier, model: mac.model)
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "PHONE", at: at(50))], to: .notificationUsage, device: phone)
        try setup.fixture.write([Fixture.interaction(type: "INStartCallIntent", contentHash: 1, duration: 25, at: at(40))], to: .callHistory)
        try setup.fixture.write([Fixture.nowPlaying("During", state: 1, storeIdentifier: "2", at: at(45))], to: .nowPlaying, device: phone)
        _ = await setup.importer.read()
        #expect(try await events(setup.library, EventRecord.notificationKind).count == 1)
        #expect(try await spans(setup.library, SpanRecord.interactionKind).count == 1)
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).count == 1)
        try await notRecording(setup.library, from: at(30), to: nil, reason: ActivityRecorder.pausedReason)
        try await setup.library.setActivityCheckpoint(ActivityCheckpoint(date: at(40), resolution: 10))
        try await setup.library.resumeActivity(at: at(65), deviceID: id, isPaused: true, source: "ActivityRecorder", application: .current)
        #expect(try await setup.library.recordingPauses(deviceID: id).ended == [DateInterval(start: at(30), end: at(65))])
        #expect(try await events(setup.library, EventRecord.notificationKind).isEmpty)
        #expect(try await spans(setup.library, SpanRecord.interactionKind).isEmpty)
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).isEmpty)
        try await setup.library.commit()
        let database = try SQLiteDatabase.beside(setup.library)
        #expect(try database.query("SELECT COUNT(*) FROM reading WHERE source = 'nowPlaying'") { $0.integer(0) } == [0])
        #expect(try database.query("SELECT COUNT(*) FROM entry") { $0.integer(0) } == [0])
    }

    @Test(arguments: [false, true]) func aLateEndBeforeAPauseAlsoEndsTheContinuation(_ resumed: Bool) async throws {
        let setup = try makeSetup()
        let pause = try await notRecording(setup.library, from: at(30), to: nil, reason: ActivityRecorder.pausedReason)
        let id = "5A5A5A5A-0000-0000-0000-000000000001"
        let begin = Fixture.focus(id, starting: true, at: at(5))
        try setup.fixture.write([begin], to: .focusMode)
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.endDate) == [at(30)])
        if resumed {
            try await setup.library.endSpan(id: pause, at: at(40), resolution: 0)
            _ = await setup.importer.read()
            #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.endDate) == [at(30), nil])
        }
        try setup.fixture.write([begin, Fixture.focus(id, starting: false, at: at(25))], to: .focusMode)
        _ = await setup.importer.read()
        if !resumed {
            try await setup.library.endSpan(id: pause, at: at(40), resolution: 0)
            _ = await setup.importer.read()
        }
        #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.endDate) == [at(25)])
    }

    @Test func everyPieceNamesTheReportButTheReportCountsOnce() async throws {
        let setup = try makeSetup()
        try await notRecording(setup.library, from: at(30), to: at(40), reason: ActivityRecorder.pausedReason)
        try await notRecording(setup.library, from: at(50), to: at(60), reason: ActivityRecorder.pausedReason)
        let call = Fixture.interaction(type: "INStartCallIntent", contentHash: 1, duration: 50, at: at(20))
        try setup.fixture.write([call], to: .callHistory)
        _ = await setup.importer.read()
        try setup.fixture.write([call], to: .callHistory, device: phone)
        _ = await setup.importer.read()
        let devices = try await setup.library.reportedDevices()
        #expect(devices.count == 2)
        for device in devices {
            #expect(device.recordCount == 1)
            #expect(device.interval == DateInterval(start: at(20), end: at(70)))
        }
        try await setup.library.commit()
        let database = try SQLiteDatabase.beside(setup.library)
        #expect(try database.query("SELECT COUNT(*) FROM importOrigin") { $0.integer(0) } == [6])
    }

    @Test func aPlayEntirelyInAPauseLeavesNoSearchEntry() async throws {
        let setup = try makeSetup()
        try await notRecording(setup.library, from: at(30), to: at(40), reason: ActivityRecorder.pausedReason)
        try setup.fixture.write([
            Fixture.nowPlaying("During", state: 1, storeIdentifier: "1", at: at(31)),
            Fixture.nowPlaying("During", state: 2, storeIdentifier: "1", at: at(35)),
        ], to: .nowPlaying)
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).isEmpty)
        try await setup.library.commit()
        let database = try SQLiteDatabase.beside(setup.library)
        #expect(try database.query("SELECT COUNT(*) FROM reading") { $0.integer(0) } == [0])
        #expect(try database.query("SELECT COUNT(*) FROM entry") { $0.integer(0) } == [0])
    }

    @Test func everyDevicesRecordsInAPauseAreLeftOutAndWhatCrossesItIsCut() async throws {
        let setup = try makeSetup()
        try await notRecording(setup.library, from: at(100), to: at(200), reason: ActivityRecorder.pausedReason)
        // The app did not run: what the system reported then is what the import is for.
        try await notRecording(setup.library, from: at(600), to: at(700), reason: "notRunning")
        let mode = "5A5A5A5A-0000-0000-0000-000000000001"
        try setup.fixture.write([Fixture.focus(mode, starting: true, at: at(0)), Fixture.focus(mode, starting: false, at: at(500))], to: .focusMode)
        try setup.fixture.write([
            Fixture.nowPlaying("Before", state: 1, storeIdentifier: "1", at: at(50)),
            Fixture.nowPlaying("During", state: 1, storeIdentifier: "2", at: at(150)),
            Fixture.nowPlaying("After", state: 1, storeIdentifier: "3", at: at(300)),
        ], to: .nowPlaying)
        try setup.fixture.write([
            Fixture.notification(from: "com.example", identifier: "PAUSED", at: at(150)),
            Fixture.notification(from: "com.example", identifier: "RECORDING", at: at(250)),
            Fixture.notification(from: "com.example", identifier: "NOT-RUNNING", at: at(650)),
        ], to: .notificationUsage)
        // A call that began before the pause and ended in it.
        try setup.fixture.write([Fixture.interaction(type: "INStartCallIntent", contentHash: 5, duration: 100, at: at(50))], to: .callHistory)
        // Another device's records of the same time are left out too: a pause is of recording.
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "PHONE", at: at(150))], to: .notificationUsage, device: phone)
        try setup.fixture.write([Fixture.nowPlaying("On the Phone", state: 1, storeIdentifier: "4", at: at(150))], to: .nowPlaying, device: phone)

        let reports = await setup.importer.read()
        #expect(reports[.nowPlaying]?.pausedCount == 2)
        #expect(reports[.notificationUsage]?.pausedCount == 2)
        #expect(reports[.focusMode]?.pausedCount == 0)

        let thisMac = try await setup.library.deviceID(identifier: mac.identifier, model: mac.model)
        // A state across the whole pause is kept before it and after it.
        let focus = try await spans(setup.library, SpanRecord.focusKind)
        #expect(focus.map(\.startDate) == [at(0), at(200)])
        #expect(focus.map(\.endDate) == [at(100), at(500)])
        #expect(focus.allSatisfy { $0.identifier == mode })
        // What played when the pause began ends then; what played when it ended begins then.
        let playing = try await spans(setup.library, SpanRecord.nowPlayingKind).filter { $0.deviceID == thisMac }
        #expect(playing.map(\.startDate) == [at(50), at(200), at(300)])
        #expect(playing.map(\.endDate) == [at(100), at(300), nil])
        #expect(playing.map(\.resolution) == [0, 0, 0])
        #expect(playing.map { try? JSONDecoder().decode(NowPlayingValue.self, from: Data($0.value.utf8)).title } == ["Before", "During", "After"])
        let call = try await spans(setup.library, SpanRecord.interactionKind)
        #expect(call.map(\.startDate) == [at(50)])
        #expect(call.map(\.endDate) == [at(100)])
        #expect(try await events(setup.library, EventRecord.notificationKind).compactMap(\.identifier).sorted() == ["NOT-RUNNING", "RECORDING"])
        // What played on the phone when the pause ended begins then.
        let onPhone = try await spans(setup.library, SpanRecord.nowPlayingKind).filter { $0.deviceID != thisMac }
        #expect(onPhone.map(\.startDate) == [at(200)])

        // A second pass changes nothing.
        let stored = try await setup.library.spans(from: at(-10), to: Date())
        _ = await setup.importer.read()
        #expect(try await setup.library.spans(from: at(-10), to: Date()) == stored)
    }

    /// A pause that goes on counts up to now: what held when it began ends there, and every
    /// device's records from its start wait until it ends, to be cut by it.
    @Test func recordsWaitWhileAPauseGoesOn() async throws {
        let setup = try makeSetup()
        let pause = try await notRecording(setup.library, from: at(100), to: nil, reason: ActivityRecorder.pausedReason)
        let mode = "5A5A5A5A-0000-0000-0000-000000000001"
        try setup.fixture.write([Fixture.focus(mode, starting: true, at: at(0))], to: .focusMode)
        var playing = [Fixture.nowPlaying("During", state: 1, storeIdentifier: "2", at: at(150))]
        try setup.fixture.write(playing, to: .nowPlaying)
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "PAUSED", at: at(160))], to: .notificationUsage)
        try setup.fixture.write([Fixture.notification(from: "com.example", identifier: "PHONE", at: at(150))], to: .notificationUsage, device: phone)

        let first = await setup.importer.read()
        #expect(first[.nowPlaying]?.recordCount == 0)
        #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.endDate) == [at(100)])
        #expect(try await spans(setup.library, SpanRecord.nowPlayingKind).isEmpty)
        #expect(try await events(setup.library, EventRecord.notificationKind).isEmpty)
        // A pass while it goes on changes nothing.
        _ = await setup.importer.read()
        #expect(try await spans(setup.library, SpanRecord.focusKind).map(\.endDate) == [at(100)])

        try await setup.library.endSpan(id: pause, at: at(200), resolution: 0)
        playing.append(Fixture.nowPlaying("After", state: 1, storeIdentifier: "3", at: at(300)))
        try setup.fixture.write(playing, to: .nowPlaying)
        let second = await setup.importer.read()
        #expect(second[.nowPlaying]?.pausedCount == 1)
        #expect(second[.notificationUsage]?.pausedCount == 2)
        // The Focus that was on goes on after the pause.
        let focus = try await spans(setup.library, SpanRecord.focusKind)
        #expect(focus.map(\.startDate) == [at(0), at(200)])
        #expect(focus.map(\.endDate) == [at(100), nil])
        let music = try await spans(setup.library, SpanRecord.nowPlayingKind)
        #expect(music.map(\.startDate) == [at(200), at(300)])
        #expect(music.map(\.endDate) == [at(300), nil])
        #expect(try await events(setup.library, EventRecord.notificationKind).isEmpty)
    }

    /// A library of a version before stores what was reported of this Mac, or of another
    /// device, in a pause; the migrations take it out once, and leave the rest.
    @Test func whatWasStoredInAPauseIsTakenOutOnce() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PausedImports-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "reportedDevices", device: mac)
            let thisMac = try #require(try database.query("SELECT id FROM device WHERE identifier = ?", [mac.identifier]) { $0.integer(0) }.first)
            try database.run("INSERT INTO device (id) VALUES (?)", thisMac + 1)
            let spans: [(kind: String, device: Int64, start: Double, end: Double?, identifier: String, value: String, source: String)] = [
                (SpanRecord.unavailableKind, thisMac, 100, 200, ActivityRecorder.logIdentifier, #"{"reason":"paused"}"#, "ActivityRecorder"),
                (SpanRecord.unavailableKind, thisMac, 600, 700, ActivityRecorder.logIdentifier, #"{"reason":"notRunning"}"#, "ActivityRecorder"),
                // Quit while paused and opened again while paused: the time between is a pause.
                (SpanRecord.unavailableKind, thisMac, 300, 400, ActivityRecorder.logIdentifier, #"{"reason":"paused"}"#, "ActivityRecorder"),
                (SpanRecord.unavailableKind, thisMac, 400, 450, ActivityRecorder.logIdentifier, #"{"reason":"notRunning"}"#, "ActivityRecorder"),
                (SpanRecord.unavailableKind, thisMac, 450, 480, ActivityRecorder.logIdentifier, #"{"reason":"paused"}"#, "ActivityRecorder"),
                (SpanRecord.focusKind, thisMac, 0, 500, "FOCUS", "{}", BiomeStream.focusMode.source),
                (SpanRecord.nowPlayingKind, thisMac, 120, 180, "IN-PAUSE", #"{"bundleID":"com.apple.Music"}"#, BiomeStream.nowPlaying.source),
                (SpanRecord.nowPlayingKind, thisMac, 650, 680, "NOT-RUNNING", #"{"bundleID":"com.apple.Music"}"#, BiomeStream.nowPlaying.source),
                (SpanRecord.nowPlayingKind, thisMac + 1, 120, 180, "PHONE", #"{"bundleID":"com.apple.Music"}"#, BiomeStream.nowPlaying.source),
                (SpanRecord.windowKind, thisMac, 50, 150, "WINDOW", "{}", "ActivityRecorder"),
            ]
            for span in spans {
                try database.run(
                    """
                    INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                    VALUES (?, ?, ?, ?, 0, ?, ?, ?, randomblob(16))
                    """,
                    span.kind, span.device, at(span.start), span.end.map(at), span.identifier, span.value, span.source
                )
            }
            for (device, seconds, identifier) in [(thisMac, 150.0, "PAUSED"), (thisMac, 420, "QUIT-WHILE-PAUSED"), (thisMac, 650, "NOT-RUNNING"), (thisMac + 1, 150, "PHONE")] {
                try database.run(
                    "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES (?, ?, ?, ?, '{}', ?)",
                    EventRecord.notificationKind, device, at(seconds), identifier, BiomeStream.notificationUsage.source
                )
            }
        }

        let library = try Library(location: location, device: mac)
        let stored = try await library.spans(from: Date(timeIntervalSince1970: 0), to: Date())
        #expect(stored.filter { $0.kind == SpanRecord.focusKind }.map { [$0.startDate, $0.endDate] } == [[at(0), at(100)], [at(200), at(300)], [at(480), at(500)]])
        #expect(stored.filter { $0.kind == SpanRecord.nowPlayingKind }.compactMap(\.identifier).sorted() == ["NOT-RUNNING"])
        // What the app recorded itself is not touched.
        #expect(stored.first { $0.kind == SpanRecord.windowKind }?.endDate == at(150))
        #expect(stored.filter { $0.kind == SpanRecord.unavailableKind }.map(\.value) == [
            #"{"reason":"paused"}"#, #"{"reason":"paused"}"#, #"{"reason":"paused"}"#, #"{"reason":"paused"}"#, StateReading.encoded(ActivityRecorder.NotRunningValue(application: .current)),
        ])
        #expect(try await events(library, EventRecord.notificationKind).compactMap(\.identifier).sorted() == ["NOT-RUNNING"])
    }

    /// A library whose entries left out of pauses only what was reported of this Mac keeps
    /// another device's records of a pause; the entry after them takes those out too.
    @Test func whatWasStoredOfAnotherDeviceInAPauseIsTakenOut() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PausedOtherDevices-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "nowPlayingGuessesDropped", device: mac)
            let thisMac = try #require(try database.query("SELECT id FROM device WHERE identifier = ?", [mac.identifier]) { $0.integer(0) }.first)
            try database.run("INSERT INTO device (id) VALUES (?)", thisMac + 1)
            let spans: [(kind: String, device: Int64, start: Double, end: Double, identifier: String, value: String, source: String)] = [
                (SpanRecord.unavailableKind, thisMac, 100, 200, ActivityRecorder.logIdentifier, #"{"reason":"paused"}"#, "ActivityRecorder"),
                (SpanRecord.nowPlayingKind, thisMac + 1, 120, 180, "IN-PAUSE", #"{"bundleID":"com.apple.Music"}"#, BiomeStream.nowPlaying.source),
                (SpanRecord.focusKind, thisMac + 1, 50, 250, "ACROSS", "{}", BiomeStream.focusMode.source),
                (SpanRecord.nowPlayingKind, thisMac + 1, 300, 400, "AFTER", #"{"bundleID":"com.apple.Music"}"#, BiomeStream.nowPlaying.source),
            ]
            for span in spans {
                try database.run(
                    """
                    INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid)
                    VALUES (?, ?, ?, ?, 0, ?, ?, ?, randomblob(16))
                    """,
                    span.kind, span.device, at(span.start), at(span.end), span.identifier, span.value, span.source
                )
            }
            for (seconds, identifier) in [(150.0, "PAUSED"), (250, "RECORDING")] {
                try database.run(
                    "INSERT INTO event (kind, deviceID, date, identifier, value, source) VALUES (?, ?, ?, ?, '{}', ?)",
                    EventRecord.notificationKind, thisMac + 1, at(seconds), identifier, BiomeStream.notificationUsage.source
                )
            }
        }

        let library = try Library(location: location, device: mac)
        let stored = try await library.spans(from: Date(timeIntervalSince1970: 0), to: Date())
        #expect(stored.filter { $0.kind == SpanRecord.nowPlayingKind }.compactMap(\.identifier) == ["AFTER"])
        let pieces = stored.filter { $0.kind == SpanRecord.focusKind }
        #expect(pieces.map { [$0.startDate, $0.endDate] } == [[at(50), at(100)], [at(200), at(250)]])
        let continuation = try #require(pieces.last)
        #expect(continuation.uuid.uuid.6 >> 4 == 7)
        #expect(try await events(library, EventRecord.notificationKind).compactMap(\.identifier) == ["RECORDING"])
    }

    // MARK: Devices

    @Test func aReportedDeviceIsListedWithWhatIsKnownOfIt() async throws {
        let setup = try makeSetup()
        try setup.fixture.writePeers([.init(identifier: phone, platform: 2, build: "24C65")])
        try setup.fixture.write([
            Fixture.appInFocus("com.example.b", starting: true, at: at(0)),
            Fixture.appInFocus("com.example.a", starting: true, at: at(10)),
            Fixture.appInFocus("com.example.b", starting: true, at: at(20)),
            Fixture.appInFocus("com.apple.springboard", starting: true, at: at(30), type: 3),
            Fixture.appInFocus("com.apple.springboard", starting: false, at: at(40)),
        ], to: .appInFocus, device: phone)
        // A device that the sync database does not list is known by its identifier alone.
        try setup.fixture.write([Fixture.notification(from: "com.example", at: at(5))], to: .notificationUsage, device: tablet)
        _ = await setup.importer.read()

        let reported = try await setup.library.reportedDevices()
        let first = try #require(reported.first { $0.device.syncIdentifier == phone })
        #expect(first.device.platform == "iPhone")
        #expect(first.interval == DateInterval(start: at(0), end: at(40)))
        #expect(first.applications == ["com.example.b", "com.example.a"])
        let second = try #require(reported.first { $0.device.syncIdentifier == tablet })
        #expect(second.device.platform == nil)
        #expect(second.applications.isEmpty)

        // An agent is told of a device without the reports of an excluded app: its moments,
        // its count and its apps are of the other reports alone.
        let allowed = try await Library.$hiddenApps.withValue(ExcludedApps([" COM.Apple.SpringBoard", "com.example.b"], counterparts: { _ in [] })) { try await setup.library.reportedDevices() }
        let shown = try #require(allowed.first { $0.device.syncIdentifier == phone })
        #expect(shown.applications == ["com.example.a"])
        #expect(shown.interval.end < at(30) && shown.recordCount < first.recordCount)
        #expect(try await Library.$hiddenApps.withValue(ExcludedApps(["com.example"], counterparts: { _ in [] })) { try await setup.library.reportedDevices() }.contains { $0.device.syncIdentifier == tablet } == false)

        try await setup.library.setLabel("Work phone", forDevice: first.device.id)
        #expect(try await setup.library.devices().first { $0.id == first.device.id }?.label == "Work phone")
        try await setup.library.setLabel("", forDevice: first.device.id)
        #expect(try await setup.library.devices().first { $0.id == first.device.id }?.label == nil)

        // The system's build of the device changed: the row says what is read now.
        try setup.fixture.writePeers([.init(identifier: phone, platform: 2, build: "24D10")])
        _ = await setup.importer.read()
        #expect(try await setup.library.devices().first { $0.id == first.device.id }?.systemBuild == "24D10")
    }
}
