import AppKit
import CWordIndex
import Synchronization
import Testing
@testable import App

/// The destructive choices in General, including what the window hears after a failure.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct StorageSettingsTests {
    @MainActor private final class Alerts {
        var shown: [NSAlert] = []
        var response: (@MainActor (NSAlert) async -> NSApplication.ModalResponse)?
        var deletions = 0
        var cleanups = 0
    }

    private func make(
        _ alerts: Alerts, system: SystemSources = .test(),
        index: @escaping @Sendable (Library, WordIndexRewrites) async throws -> Void = { library, _ in try await library.indexWords() }
    ) async throws -> AppServices {
        let folder = TemporaryFolder.current.appending(path: "StorageSettingsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder), commitInterval: .zero, indexAfterDeletion: index)
        let device = try await library.deviceID(identifier: "test", model: "Test")
        try await library.insert(EventRecord(kind: "test", deviceID: device, date: Date(timeIntervalSince1970: 10), identifier: nil, value: "{}", source: "Tests"))
        try await library.commit()
        var system = system
        system.settings.ask = { alert, _ in
            alerts.shown.append(alert)
            return await alerts.response?(alert) ?? .alertFirstButtonReturn
        }
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "StorageSettingsTests-\(UUID().uuidString)")))
        return await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
    }

    private func observe(_ services: AppServices, alerts: Alerts) -> any NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: .libraryDidDeleteRecordings, object: services.library, queue: nil) { _ in
            MainActor.assumeIsolated { alerts.deletions += 1 }
        }
    }

    @Test func onlyAShorterPeriodAsksAndNamesTheCutoff() async throws {
        let alerts = Alerts()
        let services = try await make(alerts)
        let (_, window) = settingsPane(.general, services: services)
        defer { window.close() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func choose(_ period: RetentionPeriod) async -> Bool {
            await SettingsCatalog.setRetention(period, preferences: services.preferences, ask: services.settingsSystem.ask, strings: .app, window: window, now: now)
        }
        services.preferences.retentionPeriod = .oneMonth
        #expect(await choose(.oneYear))
        #expect(await choose(.forever))
        #expect(alerts.shown.isEmpty && services.preferences.retentionPeriod == .forever)
        alerts.response = { _ in .alertSecondButtonReturn }
        #expect(await choose(.oneMonth) == false)
        let alert = try #require(alerts.shown.first)
        let cutoff = try #require(RetentionPeriod.oneMonth.cutoff(from: now))
        #expect(alert.messageText == "Recordings from before \(cutoff.formatted(date: .long, time: .omitted)) will be deleted.")
        #expect(alert.informativeText == "You can’t undo this action.")
        #expect(alert.buttons.map(\.title) == ["Delete", "Cancel"] && alert.buttons[0].hasDestructiveAction)
        #expect(services.preferences.retentionPeriod == .forever)
        alerts.response = nil
        #expect(await choose(.oneYear))
        #expect(await choose(.oneMonth))
        #expect(await choose(.oneMonth))
        #expect(alerts.shown.count == 3 && services.preferences.retentionPeriod == .oneMonth)
    }

    /// The day that the user confirmed is kept until a pass has used it, also when the app ends
    /// first and opens on a later day: the first pass keeps what the alert said is kept.
    @Test func theConfirmedDayIsKeptUntilAPassUsesIt() async throws {
        let suite = "StorageSettingsTests-\(UUID().uuidString)"
        let confirmedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let confirmed = try #require(RetentionPeriod.oneWeek.cutoff(from: confirmedAt))
        Preferences(defaults: try #require(UserDefaults(suiteName: suite))).setRetention(.oneWeek, cutoff: confirmed)
        let reopened = Preferences(defaults: try #require(UserDefaults(suiteName: suite)))
        let nextDay = confirmedAt.addingTimeInterval(86_400)
        #expect(reopened.retentionCutoff(now: nextDay) == confirmed)
        reopened.retentionCutoffWasApplied(confirmed.addingTimeInterval(-1))
        #expect(reopened.retentionCutoff(now: nextDay) == confirmed)
        reopened.retentionCutoffWasApplied(confirmed)
        #expect(reopened.retentionCutoff(now: nextDay) == RetentionPeriod.oneWeek.cutoff(from: nextDay))
        UserDefaults().removePersistentDomain(forName: suite)
    }

    /// Try Again cannot read the requests: no pass runs them, and the alert says so again
    /// rather than closing as if they were done.
    @Test func tryAgainThatCannotReadTheRequestsIsTold() async throws {
        let alerts = Alerts()
        let services = try await make(alerts)
        _ = try await services.library.requestDeletion(ofApps: ["excluded"], at: Date())
        try await services.library.commit()
        let database = try SQLiteDatabase.beside(services.library)
        try database.execute("ALTER TABLE deletion RENAME COLUMN moment TO unread")
        await services.retryDeletions()
        let untold = try await services.library.untoldDeletionProblems()
        #expect(untold.map(\.request) == [Library.unreadRequests] && untold.flatMap(\.problems) == [.recordsNotDeleted])
        try database.execute("ALTER TABLE deletion RENAME COLUMN unread TO moment")
        await services.activity.shutDown()
        await services.capture.shutDown()
        await services.audio.stop()
        try await services.library.close()
    }

    /// The request to delete all recordings cannot be stored at first. Try Again asks for it
    /// again with the moment the user confirmed: what was recorded after it stays.
    @Test func tryAgainDeletesOnlyWhatCameBeforeTheConfirmation() async throws {
        let alerts = Alerts()
        let services = try await make(alerts)
        let (_, window) = settingsPane(.general, services: services)
        defer { window.close() }
        let database = try SQLiteDatabase.beside(services.library)
        try database.execute("CREATE TRIGGER stop BEFORE INSERT ON deletion BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        let device = try await services.library.deviceID(identifier: "test", model: "Test")
        var isStopped = true
        defer { alerts.response = nil }
        alerts.response = { alert in
            guard alert.buttons.last?.title == "Try Again", isStopped else { return .alertFirstButtonReturn }
            isStopped = false
            do {
                try await Task.sleep(for: .milliseconds(10))
                try await services.library.insert(EventRecord(kind: "later", deviceID: device, date: Date(), identifier: nil, value: "{}", source: "Tests"))
                try await services.library.commit()
                try database.execute("DROP TRIGGER stop")
            } catch { Issue.record(error) }
            return .alertSecondButtonReturn
        }
        await SettingsCatalog.deleteAllRecordings(services: services, strings: .app, window: window)
        #expect(!isStopped)
        #expect(try database.query("SELECT kind FROM event WHERE kind IN ('test', 'later')") { $0.text(0) } == ["later"])
        await services.activity.shutDown()
        await services.capture.shutDown()
        await services.audio.stop()
        try await services.library.close()
    }

    @Test func aRowFailureAllowsRetryAndRestartsRecordingWithoutAnnouncingDeletion() async throws {
        let alerts = Alerts()
        var system = SystemSources.test()
        system.screen.displays = { _ in
            [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) { try ScreenImage(TestImages.screenImage()) }]
        }
        let services = try await make(alerts, system: system)
        services.preferences.audioRecording = .on
        let (_, window) = settingsPane(.general, services: services)
        let observer = observe(services, alerts: alerts)
        defer { window.close(); NotificationCenter.default.removeObserver(observer) }
        await services.activity.settle()
        try await services.library.commit()
        let database = try SQLiteDatabase.beside(services.library)
        try database.execute("CREATE TRIGGER stop BEFORE DELETE ON event BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        var retries = 0
        defer { alerts.response = nil }
        alerts.response = { alert in
            if alert.buttons.last?.title == "Try Again" {
                retries += 1
                if retries == 1 {
                    // The log says it writes once its start has finished.
                    await services.activity.settle()
                    #expect(alerts.deletions == 0 && services.activity.logStatus.isLogging && services.audio.status.isOn)
                    await services.capture.restartTask?.value
                    #expect(services.capture.state == .capturing)
                    do {
                        await services.activity.settle()
                        try await services.library.commit()
                        try database.execute("DROP TRIGGER stop")
                    } catch { Issue.record(error) }
                    return .alertSecondButtonReturn
                }
            }
            return .alertFirstButtonReturn
        }
        await SettingsCatalog.deleteAllRecordings(services: services, strings: .app, window: window)
        #expect(alerts.shown.first?.buttons.map(\.title) == ["Delete All Recordings", "Cancel"])
        #expect(alerts.shown.dropFirst().map(\.messageText) == ["The Recordings Couldn’t Be Deleted"])
        #expect(alerts.shown.last?.informativeText == "The recordings are still in the library.")
        await services.capture.restartTask?.value
        await services.activity.settle()
        #expect(alerts.deletions == 1 && services.activity.logStatus.isLogging && services.audio.status.isOn)
        #expect(services.capture.state == .capturing)
        #expect(try database.query("SELECT id FROM event WHERE kind = 'test'") { $0.integer(0) }.isEmpty)
        await services.activity.shutDown()
        await services.capture.shutDown()
        await services.audio.stop()
        try await services.library.close()
    }

    /// A program that reads the library while all recordings are deleted holds neither the
    /// files nor the deletion back: the deletion is announced, nothing more is said, and
    /// recording goes on.
    @Test func aReaderThatStaysDuringDeleteAllIsNoProblem() async throws {
        let alerts = Alerts()
        let services = try await make(alerts)
        services.preferences.isRecordingEnabled = true
        let (pane, window) = settingsPane(.general, services: services)
        await pane.loaded()
        let used = try #require(pane.rowView("general.storage.used"))
        let initialRead = try #require(used.valueTask)
        await initialRead.value
        let observer = observe(services, alerts: alerts)
        defer { window.close(); NotificationCenter.default.removeObserver(observer) }
        let cleanup = NotificationCenter.default.addObserver(forName: .libraryDidFinishCleanup, object: services.library, queue: nil) { _ in
            MainActor.assumeIsolated { alerts.cleanups += 1 }
        }
        defer { NotificationCenter.default.removeObserver(cleanup) }
        let reader = try SQLiteDatabase.beside(services.library)
        try reader.execute("BEGIN; SELECT id FROM event")
        let library = services.library
        let device = try #require(try await library.devices().first { $0.identifier == "test" })
        await SettingsCatalog.deleteAllRecordings(services: services, strings: .app, window: window)
        #expect(alerts.shown.count == 1 && alerts.cleanups == 1)
        #expect(used.valueTask != nil && used.valueTask != initialRead)
        await used.valueTask?.value
        #expect(!used.valueText.isEmpty)
        try reader.execute("ROLLBACK")
        try await library.insert(EventRecord(kind: "new", deviceID: device.id, date: Date(), identifier: nil, value: "{}", source: "Tests"))
        try await library.commit()
        #expect(try reader.query("SELECT kind FROM event WHERE kind = 'new'") { $0.text(0) } == ["new"])
        await services.activity.settle()
        #expect(alerts.deletions == 1 && services.activity.logStatus.isLogging)
        await services.activity.shutDown()
        await services.capture.shutDown()
        await services.audio.stop()
        try await services.library.close()
    }

    @Test func failuresRemovingBothKindsOfVectorsAreReportedTogether() async throws {
        let alerts = Alerts()
        let services = try await make(alerts)
        let (_, window) = settingsPane(.general, services: services)
        defer { window.close() }
        // Text whose entries the deletion takes out of the vectors.
        let device = try await services.library.deviceID(identifier: "test", model: "Test")
        try await services.library.insert(
            SpanRecord(
                kind: WindowContentSource.kind, deviceID: device, startDate: Date(timeIntervalSince1970: 10), endDate: Date(timeIntervalSince1970: 20),
                resolution: 0, value: StateReading.encoded(WindowContentValue(bundleID: "notes", elementCount: 1)), source: "Tests"
            ),
            text: TextReading(source: .accessibility, passages: [.init(part: .frontWindow, text: "window text")])
        )
        try await services.library.commit()
        // Both folders are behind a link that cannot be followed, even by the owner.
        let vectors = services.library.location.vectorsDirectory
        try FileManager.default.createSymbolicLink(atPath: vectors.path, withDestinationPath: vectors.lastPathComponent)
        await SettingsCatalog.deleteAllRecordings(services: services, strings: .app, window: window)
        let error = try #require(alerts.shown.last)
        #expect(error.informativeText.contains("Some picture data couldn’t be removed."))
        #expect(error.informativeText.contains("The search index couldn’t be updated."))
        try FileManager.default.removeItem(at: vectors)
        await services.activity.shutDown()
        await services.capture.shutDown()
        await services.audio.stop()
        try await services.library.close()
    }

    @Test func retentionAnnouncesOnlyCommittedChangesAndRetriesOnTheNextPass() async throws {
        let alerts = Alerts()
        let services = try await make(alerts)
        let observer = observe(services, alerts: alerts)
        defer { NotificationCenter.default.removeObserver(observer) }
        // The trigger is in place before the change of period, which starts an import pass.
        let database = try SQLiteDatabase.beside(services.library)
        try database.execute("CREATE TRIGGER stop BEFORE DELETE ON event BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        services.preferences.retentionPeriod = .oneMonth
        await services.applyRetention().value
        #expect(alerts.deletions == 0)
        try await services.library.commit()
        try database.execute("DROP TRIGGER stop")
        try database.execute("BEGIN; SELECT id FROM event")
        await services.applyRetention().value
        #expect(alerts.deletions == 1)
        try database.execute("ROLLBACK")
        await services.applyRetention().value
        #expect(alerts.deletions == 1 && alerts.shown.isEmpty)
        #expect(try database.query("SELECT COUNT(*) FROM event") { $0.integer(0) } == [0])
        try await services.library.close()
    }

    @Test func retentionCoalescesThroughIndexingAndFinishesBeforeQuit() async throws {
        let held = TestSuspension()
        defer { held.release() }
        let passes = Mutex(0)
        let services = try await make(Alerts()) { library, _ in
            passes.withLock { $0 += 1 }
            await held.suspendOnce()
            try await library.indexWords()
        }
        let library = services.library
        let database = try SQLiteDatabase.beside(library)
        services.preferences.retentionPeriod = .oneMonth
        _ = services.startRetention()
        let first = services.applyRetention()
        try await held.waitForArrival(during: first)
        let url = library.location.chunkURL(relativePath: "unlisted.mov")
        try Data([1]).write(to: url)
        try database.execute("INSERT INTO fileToRemove (path) VALUES ('Chunks/unlisted.mov')")
        let second = services.applyRetention()
        #expect(first == second && second == services.applyRetention())
        #expect(passes.withLock { $0 } == 1 && FileManager.default.fileExists(atPath: url.path))
        held.release()
        await second.value
        #expect(passes.withLock { $0 } == 2 && !FileManager.default.fileExists(atPath: url.path))
        services.preferences.showsInDock.toggle()
        await services.finishDeletions()
        #expect(passes.withLock { $0 } == 2)
        services.beginTermination()
        await services.finishDeletions()
        await services.applyRetention().value
        #expect(passes.withLock { $0 } == 2)
        await services.capture.shutDown()
        await services.audio.stop()
        try await library.close()
    }

    @Test func terminationWaitsForActiveRetentionAndDropsTheQueuedCutoff() async throws {
        let held = TestSuspension()
        defer { held.release() }
        let passes = Mutex(0)
        let services = try await make(Alerts()) { library, _ in
            passes.withLock { $0 += 1 }
            await held.suspendOnce()
            try await library.indexWords()
        }
        services.preferences.retentionPeriod = .oneMonth
        let first = services.applyRetention()
        try await held.waitForArrival(during: first)
        let queued = services.applyRetention()
        services.beginTermination()
        held.release()
        await services.finishDeletions()
        await queued.value
        #expect(first == queued && passes.withLock { $0 } == 1)
        await services.capture.shutDown()
        await services.audio.stop()
        try await services.library.close()
    }

    /// What was recorded is safe on the disk before quitting waits for a deletion's work.
    @Test func quittingFinishesTheRecordingBeforeADeletion() async throws {
        let held = TestSuspension()
        defer { held.release() }
        var system = SystemSources.test()
        system.screen.displays = { _ in
            [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) { try ScreenImage(TestImages.screenImage()) }]
        }
        let services = try await make(Alerts(), system: system) { library, _ in
            await held.suspendOnce()
            try await library.indexWords()
        }
        let database = try SQLiteDatabase.beside(services.library)
        services.activity.start()
        await services.activity.settle()
        await services.capture.restart(after: .zero).value
        #expect(services.capture.state == .capturing)
        func movies(sealed: Bool) throws -> Int64 {
            try database.query("SELECT COUNT(*) FROM chunk WHERE isSealed = \(sealed ? 1 : 0)") { $0.integer(0) }.first ?? 0
        }
        try await wait(until: "a movie is being written") { (try? movies(sealed: false)) == 1 }
        services.preferences.retentionPeriod = .oneMonth
        let retention = services.applyRetention()
        try await held.waitForArrival(during: retention)
        services.beginTermination()
        let isDone = Mutex(false)
        let quitting = Task {
            await services.finishTermination()
            isDone.withLock { $0 = true }
        }
        try await wait(until: "the movie is finished and committed") { (try? movies(sealed: true)) == 1 && (try? movies(sealed: false)) == 0 }
        #expect(!isDone.withLock { $0 })
        held.release()
        await quitting.value
    }

    @Test func theConfirmedLocalDayIsKeptIncludingItsFirstInstant() async throws {
        let alerts = Alerts()
        let services = try await make(alerts)
        _ = services.startRetention()
        let (_, window) = settingsPane(.general, services: services)
        defer { window.close() }
        let now = Date(timeIntervalSince1970: 1_700_045_678)
        let boundary = try #require(RetentionPeriod.oneMonth.cutoff(from: now))
        #expect(Calendar.current.startOfDay(for: boundary) == boundary)
        let library = services.library
        let device = try await library.deviceID(identifier: "test", model: "Test")
        for offset in [-1, 0, 1] {
            try await library.insert(EventRecord(
                kind: "edge", deviceID: device, date: boundary.addingTimeInterval(Double(offset)), identifier: "\(offset)", value: "{}", source: "Tests"
            ))
        }
        #expect(await SettingsCatalog.setRetention(.oneMonth, preferences: services.preferences, ask: services.settingsSystem.ask, strings: .app, window: window, now: now))
        await services.finishDeletions()
        let database = try SQLiteDatabase.beside(library)
        #expect(try database.query("SELECT identifier FROM event WHERE kind = 'edge' ORDER BY date") { $0.text(0) } == ["0", "1"])
        try await library.close()
    }

    /// A Delete All that quitting cut off fails to clear at the pass at launch. The alert at
    /// launch says so, and its Try Again clears what was recorded before the request.
    @Test func theLaunchAlertsTryAgainClearsAfterAFailedClear() async throws {
        let alerts = Alerts()
        let services = try await make(alerts)
        let library = services.library
        _ = try await library.requestDeletion(ofApps: nil, at: Date())
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        try database.execute("CREATE TRIGGER stop BEFORE DELETE ON event BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        await services.startRetention().value
        #expect(try database.query("SELECT COUNT(*) FROM event") { $0.integer(0) } == [1])
        alerts.response = { alert in
            guard alerts.shown.count == 1 else { return .alertFirstButtonReturn }
            try? database.execute("DROP TRIGGER stop")
            return .alertSecondButtonReturn
        }
        await SettingsCatalog.tellDeletionProblems(services: services, strings: .app) { alert in
            alerts.shown.append(alert)
            return await alerts.response?(alert) ?? .alertFirstButtonReturn
        }
        #expect(alerts.shown.map(\.messageText) == ["The Recordings Couldn’t Be Deleted"])
        #expect(try database.query("SELECT COUNT(*) FROM event") { $0.integer(0) } == [0])
        #expect(try await library.pendingDeletions().isEmpty)
        await services.activity.shutDown()
        await services.capture.shutDown()
        await services.audio.stop()
        try await library.close()
    }

    /// A library of the version before requests were kept lists files to remove. Opened with
    /// recordings kept forever, the pass at launch removes them.
    @Test func thePassAtLaunchRemovesListedFilesWhenRecordingsAreKeptForever() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "StorageSettingsTests-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try Library.migrate(database, at: location, through: "windowsInTheDateIndex", device: DeviceIdentity(identifier: "example", model: "Test1,1"))
        let movie = location.chunkURL(relativePath: "2026-12/11/9-left.mov")
        try FileManager.default.createDirectory(at: movie.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: movie)
        try database.run("INSERT INTO fileToRemove (path) VALUES (?)", location.pathInLibrary(ofChunk: "2026-12/11/9-left.mov"))
        let library = try await Library.open(at: { location }, device: { DeviceIdentity(identifier: "example", model: "Test1,1") })
        var system = SystemSources.test()
        system.settings.ask = { _, _ in .alertFirstButtonReturn }
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "StorageSettingsTests-\(UUID().uuidString)")))
        preferences.retentionPeriod = .forever
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        await services.startRetention().value
        #expect(!FileManager.default.fileExists(atPath: movie.path))
        #expect(try database.query("SELECT COUNT(*) FROM fileToRemove") { $0.integer(0) } == [0])
        try await library.close()
    }

    @Test(arguments: [false, true]) func deletionHoldsAllRecordersAcrossWakeAndPreferenceChanges(quitting: Bool) async throws {
        let held = TestSuspension()
        defer { held.release() }
        var system = SystemSources.test()
        system.screen.displays = { _ in
            [CaptureDisplay(id: 1, scale: 1, menuBarHeight: 0) { try ScreenImage(TestImages.screenImage()) }]
        }
        let services = try await make(Alerts(), system: system)
        // Held once the records are cleared, before recording begins again.
        await services.library.endDeletions { step in
            if step == .clear { await held.suspendOnce() }
            return false
        }
        services.preferences.audioRecording = .on
        services.activity.start()
        await services.capture.restartTask?.value
        let first = Task { await services.deleteAllRecordings() }
        try await held.waitForArrival(during: first)
        services.preferences.isRecordingEnabled = false
        services.preferences.isRecordingEnabled = true
        system.announcements.workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        system.announcements.application.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await services.capture.restart(after: .zero).value
        services.audio.synchronize()
        #expect(!services.activity.logStatus.isLogging && !services.audio.status.isOn && services.capture.state == .paused)
        let started = AsyncStream<Void>.makeStream()
        let second = Task {
            started.continuation.yield()
            return await services.deleteAllRecordings()
        }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        if quitting { services.beginTermination() }
        held.release()
        let a = await first.value
        let b = await second.value
        // Each click is a request of its own; one made while the app quits waits for the next launch.
        #expect(a.isComplete && (quitting || b.isComplete))
        await services.finishDeletions()
        await services.capture.restartTask?.value
        #expect(services.activity.logStatus.isLogging == !quitting && services.audio.status.isOn == !quitting)
        #expect(services.capture.state == (quitting ? .paused : .capturing))
        await services.capture.shutDown()
        await services.audio.stop()
        await services.activity.shutDown()
        try await services.library.close()
    }
}
