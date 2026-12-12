import AppKit
import Testing
@testable import App

@Suite(.temporaryFolder) @MainActor struct ModelStatusViewTests {
    private func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }

    /// The note and the button for the model itself (the other one, Resume, stands before it).
    private func parts(of view: ModelStatusView) throws -> (note: NSTextField, button: NSButton) {
        (try #require(descendants(of: view).compactMap { $0 as? NSTextField }.first), try #require(descendants(of: view).compactMap { $0 as? NSButton }.last))
    }

    /// The visible buttons of a row of Settings, by title.
    private func buttons(of row: SettingsRowView) -> [String] { row.actionButtons.filter { !$0.isHidden }.map(\.title) }

    /// What the search panel's view and the row in Settings say in each state a store can
    /// be in. Images go to the preview folder when one is given (`TEST_RUNNER_PREVIEW_DIRECTORY`).
    @Test(.timeLimit(.minutes(1))) func theViewAndTheRowSayWhatIsTrueOfTheModel() async throws {
        let directory = TemporaryFolder.current.appending(path: "ModelStatusViewTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        let server = try await TestHTTPServer()
        defer { server.stop() }

        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "ModelStatusViewTests-\(UUID().uuidString)")))

        // A download paused because the network is in Low Data Mode, which the user can resume.
        let paused = ModelStore(
            package: PictureModel.standard.package, location: location, conditions: .test(network: .constrained), preferences: preferences,
            onInstalled: { _ in }, onDeleted: {}
        )
        let pictures = ModelStatusView(store: paused, wording: .pictures, width: 380)
        let picturesRow = SettingsRowView(row: SettingsCatalog.modelRow("search.pictureModel", "Picture Model", store: paused, wording: .pictures))
        #expect(picturesRow.valueText == ByteCountFormatter.string(fromByteCount: paused.package.byteCount, countStyle: .file) && buttons(of: picturesRow) == ["Download"])
        paused.download()
        while paused.state != .waiting(0, .constrainedNetwork) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try parts(of: pictures).note.stringValue == "The download is paused while in Low Data Mode to reduce network data usage.")
        let pausedButtons = descendants(of: pictures).compactMap { $0 as? NSButton }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.title)
        #expect(pausedButtons == ["Resume", "Cancel"])
        // The row: the reason under the title, a circle for how far it came, and the same buttons.
        picturesRow.refresh()
        #expect(picturesRow.noteText == "The download is paused while in Low Data Mode to reduce network data usage." && buttons(of: picturesRow) == ["Resume", "Cancel"])
        #expect(picturesRow.progress?.isHidden == false && picturesRow.progress?.style == .spinning && picturesRow.progress?.isIndeterminate == false && picturesRow.valueText.isEmpty)

        // A model whose download fails and then succeeds.
        let archiveFolder = TemporaryFolder.current.appending(path: "archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: archiveFolder, withIntermediateDirectories: true)
        try TestArchive.make(["tokenizer.json": Data("words".utf8)], at: archiveFolder.appending(path: "test-model.aar"))
        let contents = try Data(contentsOf: archiveFolder.appending(path: "test-model.aar"))
        let archive = TestArchive.description(of: contents, at: server.baseURL.appending(path: "test-model.aar"), unpackedByteCount: 5)
        let store = ModelStore(
            package: ModelPackage(identifier: "test-model", productNames: ["tokenizer.json"], archives: [archive]), location: location,
            conditions: .test(), preferences: preferences, onInstalled: { _ in }, onDeleted: {}
        )
        let search = ModelStatusView(store: store, wording: .search, width: 380)
        let searchRow = SettingsRowView(row: SettingsCatalog.modelRow("search.searchModel", "Search Model", store: store, wording: .search))
        let size = ByteCountFormatter.string(fromByteCount: archive.byteCount, countStyle: .file)
        #expect(try parts(of: search).note.stringValue == "Search finds the words you type. To also find text with a similar meaning, download the search model (\(size)).")
        #expect(try parts(of: search).button.title == "Download")
        #expect(try !parts(of: search).button.isHiddenOrHasHiddenAncestor)
        #expect(searchRow.noteText == "Search finds the words you type. To also find text with a similar meaning, download the search model (\(size)).")
        #expect(searchRow.valueText == size && buttons(of: searchRow) == ["Download"] && searchRow.progress?.isHidden == true)

        store.download()
        while store.state != .notDownloaded { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try parts(of: search).note.stringValue.hasPrefix("The search model could not be downloaded. Please try again later.\n\n"))
        #expect(try parts(of: search).button.title == "Download")
        // The row says why in one paragraph with the offer, and marks its state.
        searchRow.refresh()
        #expect(searchRow.noteText == "The search model could not be downloaded. Please try again later. Search finds the words you type. To also find text with a similar meaning, download the search model (\(size)).")
        #expect(buttons(of: searchRow) == ["Download"] && searchRow.valueText == size)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let stack = NSStackView(views: [search, pictures])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        window.contentView = stack
        window.layoutIfNeeded()
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(stack, appearance: appearance, name: "model-status-\(name)")
        }

        server.setFile(contents, at: "test-model.aar")
        store.download()
        while store.state != .installed { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try parts(of: search).note.stringValue == "Search finds the words you type and text with a similar meaning.")
        // The search panel's view offers nothing for a model that is installed; the row in
        // Settings says what deleting gives back and asks before it deletes.
        #expect(try parts(of: search).button.isHiddenOrHasHiddenAncestor)
        searchRow.refresh()
        #expect(searchRow.noteText == "Search finds the words you type and text with a similar meaning.")
        #expect(searchRow.valueText == ByteCountFormatter.string(fromByteCount: 5, countStyle: .file) && buttons(of: searchRow) == ["Delete…"] && searchRow.actionButtons[0].hasDestructiveAction)
        #expect(ModelStatusView.Wording.search.deleteQuestion == "Are you sure you want to delete the search model?" && ModelStatusView.Wording.search.deleteTitle == "Delete Search Model")
        // Without a window there is nothing to ask in, and nothing is deleted.
        searchRow.actionButtons[0].performClick(nil)
        #expect(store.state == .installed)
        paused.cancelDownload()
    }
}
