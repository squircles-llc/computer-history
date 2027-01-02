import AppKit
import Testing
@testable import App

/// Apps added to Excluded Apps: Settings offers to delete what was recorded of them, keeps it
/// by default, deletes it when asked, and says what it could not delete.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ExcludedAppsDeletionTests {
    /// The alerts Settings shows, answered by the button the test names, by its index.
    final class Answers {
        var alerts: [NSAlert] = []
        var answer: (NSAlert) -> Int = { _ in 0 }
        /// Each alert as it is shown.
        let shown: AsyncStream<NSAlert>
        private let continuation: AsyncStream<NSAlert>.Continuation

        init() { (shown, continuation) = AsyncStream.makeStream() }

        func ask(_ alert: NSAlert) -> NSApplication.ModalResponse {
            alerts.append(alert)
            continuation.yield(alert)
            return NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + answer(alert))
        }
    }

    private let apps = AppCatalog()

    /// Services on a library that holds what was typed in Notes, the General pane, and its list
    /// of excluded apps.
    private func make(_ answers: Answers) async throws -> (services: AppServices, pane: SettingsPageViewController, window: NSWindow, list: SettingsAppList) {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "ExcludedAppsDeletionTests-\(UUID().uuidString)")))
        try await library.insert(EventRecord(
            kind: InputEventRecorder.typedTextKind, deviceID: try await library.deviceID(identifier: "test-device", model: "Test"),
            date: Date(timeIntervalSinceReferenceDate: 800_000_000), identifier: nil, value: "{\"bundleID\":\"com.example.notes\"}", source: "Tests"
        ))
        try await library.commit()
        var system = SystemSources.test()
        let installed: [AppCatalog.Application] = [.init(bundleID: "com.example.notes", name: "Notes"), .init(bundleID: "com.example.mail", name: "Mail")]
        system.applications.installedApplications = { installed }
        system.applications.installed = { bundleID in
            installed.first { $0.bundleID == bundleID }.map { AppCatalog.SystemApplication(name: $0.name, icon: NSImage(size: NSSize(width: 32, height: 32)), defaultIcon: nil) }
        }
        system.settings.ask = { alert, _ in answers.ask(alert) }
        await apps.restore(from: library, sources: system.applications)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ExcludedAppsDeletionTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        let (pane, window) = settingsPane(.general, services: services, apps: apps)
        await pane.loaded()
        return (services, pane, window, try #require(pane.groupViews.compactMap(\.apps).first))
    }

    private func holdsNotes(_ services: AppServices) async throws -> Bool {
        try await services.library.holdsRecordings(ofApps: ["com.example.notes"])
    }

    @Test func addingAnAppWithRecordingsOffersToDeleteThemAndKeepsThemByDefault() async throws {
        let answers = Answers()
        let (services, _, window, list) = try await make(answers)
        defer { window.close() }
        // The app is added through the sheet, as the user adds it.
        list.present = { _, _ in }
        list.addButton.performClick(nil)
        let sheet = try #require(list.sheet)
        await sheet.loaded()
        sheet.table.tableView.selectRowIndexes([try #require(sheet.table.applications.firstIndex { $0.name == "Notes" })], byExtendingSelection: false)
        sheet.addButton.performClick(nil)

        var shown = answers.shown.makeAsyncIterator()
        let offer = try #require(await shown.next())
        #expect(offer.messageText == "Delete earlier recordings of “Notes”?")
        #expect(offer.informativeText == "Every picture that shows the app and everything else recorded from it will be deleted, including markers and microphone recordings. You can’t undo this action.")
        // Keeping is the default button, the one Return presses; deleting is marked destructive.
        #expect(offer.buttons.map(\.title) == ["Keep", "Delete"] && offer.buttons[0].keyEquivalent == "\r" && offer.buttons[1].hasDestructiveAction)
        try await services.library.commit()
        #expect(try await holdsNotes(services))
        #expect(services.preferences.excludedBundleIDs == ["com.example.notes"])
    }

    @Test func deleteDeletesTheAppsRecordingsAndSaysNothingMore() async throws {
        let answers = Answers()
        answers.answer = { $0.buttons.first?.title == "Keep" ? 1 : 0 }
        let (services, _, window, _) = try await make(answers)
        defer { window.close() }
        services.preferences.excludedBundleIDs = ["com.example.notes"]
        await SettingsCatalog.offerToDeleteRecordings(of: ["com.example.notes"], services: services, apps: apps, strings: .app, window: window)
        #expect(answers.alerts.count == 1)
        #expect(try await !holdsNotes(services))
    }

    @Test func anAppWithNothingRecordedOrNoLongerExcludedIsNotOffered() async throws {
        let answers = Answers()
        let (services, _, window, _) = try await make(answers)
        defer { window.close() }
        services.preferences.excludedBundleIDs = ["com.example.mail"]
        await SettingsCatalog.offerToDeleteRecordings(of: ["com.example.mail"], services: services, apps: apps, strings: .app, window: window)
        #expect(answers.alerts.isEmpty)
        // An app taken off the list again before the offer (Undo) is not offered either.
        services.preferences.excludedBundleIDs = []
        await SettingsCatalog.offerToDeleteRecordings(of: ["com.example.notes"], services: services, apps: apps, strings: .app, window: window)
        #expect(answers.alerts.isEmpty)
    }

    /// A deletion that fails says so; Try Again deletes again, and OK ends.
    @Test func aDeletionThatFailsIsSaidAndCanBeTriedAgain() async throws {
        let answers = Answers()
        var tries = 0
        // Delete at the offer, Try Again at the first failure, OK at the second; OK at anything else.
        answers.answer = { alert in
            if alert.messageText.hasPrefix("Delete earlier recordings") { return 1 }
            guard alert.messageText == "The Recordings Couldn’t Be Deleted" else { return 0 }
            tries += 1
            return tries == 1 ? 1 : 0
        }
        let (services, _, window, _) = try await make(answers)
        defer { window.close() }
        services.preferences.excludedBundleIDs = ["com.example.notes"]
        // A closed library deletes nothing.
        try await services.library.close()
        await SettingsCatalog.offerToDeleteRecordings(of: ["com.example.notes"], services: services, apps: apps, strings: .app, window: window)
        #expect(answers.alerts.map(\.messageText) == ["Delete earlier recordings of “Notes”?", "The Recordings Couldn’t Be Deleted", "The Recordings Couldn’t Be Deleted"])
        #expect(answers.alerts.last?.informativeText == "The recordings are still in the library.")
        #expect(answers.alerts.last?.buttons.map(\.title) == ["OK", "Try Again"])
    }

    /// The run before ended while Notes used the microphone, and the activity log cannot end
    /// that use at launch. Until it has, the use takes in all later sound, so the records of
    /// Notes wait and the alert says so. Once the log has ended it, Try Again deletes them and
    /// keeps the sound after the use.
    @Test func theRecordsOfAnAppWaitUntilTheActivityLogHasEndedTheRunBefore() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "ExcludedAppsDeletionTests-\(UUID().uuidString)"))
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let before = try Library(location: location)
        let device = try await before.deviceID(identifier: DeviceIdentity.current.identifier, model: DeviceIdentity.current.model)
        _ = try await before.recordTestSound(.microphone, at: start, samples: [Float](repeating: 0.25, count: 10 * SoundTrack.sampleRate))
        try await before.insert(SpanRecord(
            kind: AudioStateSource.inputUseKind, deviceID: device, startDate: start + 2, endDate: nil, resolution: 0,
            identifier: "1", value: #"{"bundleID":"com.example.notes"}"#, source: "ActivityRecorder"
        ))
        try await before.close()
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF endDate ON span WHEN OLD.endDate IS NULL BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        let library = try Library(location: location)
        let answers = Answers()
        var system = SystemSources.test()
        system.settings.ask = { alert, _ in answers.ask(alert) }
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ExcludedAppsDeletionTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        services.activity.start()
        await services.activity.settle()
        func microphone() async throws -> [[TimeInterval?]] {
            try await library.sounds(from: start, to: start + 10).filter { $0.track == .microphone }.map {
                [$0.startDate.timeIntervalSince(start), $0.endDate?.timeIntervalSince(start)]
            }
        }
        // Try Again once the log has ended the use; OK after that.
        var tries = 0
        answers.answer = { alert in
            guard alert.messageText == "Some Recordings Couldn’t Be Deleted" else { return 0 }
            tries += 1
            try? database.execute("DROP TRIGGER stop")
            services.activity.readNow()
            return 1
        }
        let deletion = await services.deleteRecordings(ofApps: ["com.example.notes"])
        #expect(try await microphone() == [[0, 10]])
        await SettingsCatalog.tellDeletionProblems(after: deletion, services: services, strings: .app) { answers.ask($0) }
        #expect(tries == 1)
        #expect(try await library.pendingDeletions().isEmpty)
        let kept = try await microphone()
        #expect(kept.count == 2 && kept.last?.last == 10, "\(kept)")
        await services.activity.shutDown()
        try await library.close()
    }

    /// The offer asks about recordings of unknown apps only where there are some, and keeps them
    /// unless the user says otherwise.
    @Test func theOfferAsksAboutRecordingsOfUnknownApps() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "ExcludedAppsDeletionTests-\(UUID().uuidString)")))
        let answers = Answers()
        var system = SystemSources.test()
        system.settings.ask = { alert, _ in answers.ask(alert) }
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ExcludedAppsDeletionTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: system)
        for hasUnnamedFiles in [false, true] {
            await SettingsCatalog.askToDeleteRecordings(
                of: ["com.example.notes"], services: services, apps: .shared, strings: .app, window: NSWindow(), hasUnnamedFiles: hasUnnamedFiles
            )
            let offer = try #require(answers.alerts.last)
            #expect(offer.showsSuppressionButton == hasUnnamedFiles)
            #expect(offer.suppressionButton?.state != .on)
            #expect(offer.suppressionButton?.title == "Also delete recordings from unknown apps" || !hasUnnamedFiles)
        }
        await services.activity.shutDown()
        try await library.close()
    }

    /// A row says what is being done about its app, and nothing once that is over.
    @Test func aRowShowsThatItsAppIsBeingDeleted() {
        let cell = SettingsListCellView(identifier: NSUserInterfaceItemIdentifier("app"), iconPoints: 20)
        cell.show(name: "Safari")
        func texts(_ view: NSView) -> [String] {
            view.isHidden ? [] : ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
        }
        cell.activity = "Deleting Recordings…"
        #expect(texts(cell) == ["Safari", "Deleting Recordings…"])
        cell.activity = nil
        #expect(texts(cell) == ["Safari"])
    }

    @Test func onlyDeferredPictureCleanupRemainsAfterTheAppsRowsAreGone() {
        let alert = SettingsCatalog.deletionAlert(for: [.pictureDataNotRemoved, .pictureDataNotRemoved], strings: .app)
        #expect(alert.buttons.map(\.title) == ["OK"])
        #expect(alert.messageText == "Some picture data couldn’t be removed.")
        #expect(alert.informativeText.isEmpty)
    }

    @Test func whatCouldNotBeDeletedIsSaidOnceForEachReason() {
        let reasons = SettingsCatalog.reasons([.soundBeingRecorded, .recordsNotDeleted, .pictureDataNotRemoved, .soundBeingRecorded], strings: .app)
        #expect(reasons == [
            "Sound that was still being recorded is deleted when you try again.",
            "An unexpected error occurred.",
            "Some picture data couldn’t be removed.",
        ])
    }
}
