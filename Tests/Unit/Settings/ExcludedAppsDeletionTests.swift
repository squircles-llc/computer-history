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

    private func notesCount(_ services: AppServices) async throws -> RecordingsDeletion.Counts {
        try await services.library.recordingsCount(ofApps: ["com.example.notes"])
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
        #expect(offer.informativeText == "Pictures of the screen that show the app will be deleted, with their text and markers. So will what the app played, its sound, what your microphone recorded while the app used it, and what you typed, clicked and copied in the app.\n\nYou can’t undo this action.")
        // Keeping is the default button, the one Return presses; deleting is marked destructive.
        #expect(offer.buttons.map(\.title) == ["Keep", "Delete"] && offer.buttons[0].keyEquivalent == "\r" && offer.buttons[1].hasDestructiveAction)
        try await services.library.commit()
        #expect(try await notesCount(services).events == 1)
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
        #expect(try await notesCount(services) == .zero)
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
        #expect(answers.alerts.last?.informativeText == "An unexpected error occurred.")
        #expect(answers.alerts.last?.buttons.map(\.title) == ["OK", "Try Again"])
    }

    @Test func onlyDeferredPictureCleanupRemainsAfterTheAppsRowsAreGone() {
        let deletion = RecordingsDeletion(
            commit: .complete, deleted: .init(frames: 1), remaining: .zero,
            problems: [.pictureVectorsNotRemoved(error: CocoaError(.fileWriteNoPermission))]
        )
        let alert = SettingsCatalog.deletionAlert(for: deletion, forApps: true, strings: .app)
        #expect(alert.buttons.map(\.title) == ["OK"])
        #expect(alert.messageText == "Some picture data couldn’t be removed.")
        #expect(alert.informativeText.isEmpty)
    }

    @Test func whatCouldNotBeDeletedIsSaidOnceForEachReason() {
        struct Failure: LocalizedError { var errorDescription: String? { "The disk is full." } }
        let reasons = SettingsCatalog.reasons(
            [.statesStillHold(spanCount: 1), .recordsNotDeleted(error: Failure()), .pictureVectorsNotRemoved(error: Failure()), .statesStillHold(spanCount: 2)],
            someDeleted: true, strings: .app
        )
        #expect(reasons == [
            "Some of what was recorded in the apps is still in the library.",
            "Activity that hasn’t ended yet is deleted when you try again after it ends.",
            "An unexpected error occurred.",
            "Some picture data couldn’t be removed.",
        ])
    }
}
