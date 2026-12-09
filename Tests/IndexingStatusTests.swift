import AppKit
import Testing
@testable import App

/// How far indexing has come: the counts read from a library, and the rows in Settings
/// that show them. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite struct IndexingStatusTests {
    @Test func theCountsComeFromTheLibrary() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "IndexingStatusTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try Library(location: LibraryLocation(directory: directory))
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for id in 1...3 {
            try await library.insert(FrameRecord(id: Int64(id), date: start.addingTimeInterval(Double(id)), chunkID: 1, chunkIndex: id - 1, windowSpanID: nil))
        }
        try await library.sealChunk(id: 1, frameCount: 3, byteCount: 10)
        for id in 1...2 {
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Frame \(id)")]), forFrame: Int64(id))
            try await library.setTextState(.read, forFrame: Int64(id))
        }
        try await library.indexWords()

        let services = AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "IndexingStatusTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds()
        )
        let progress = try await services.indexingProgress()
        #expect(progress.text == .init(done: 2, total: 3))
        #expect(progress.words == .init(done: 2, total: 2))
        // Without the models, nothing is indexed by meaning or for pictures, and that is said.
        #expect(progress.meaning == .needsModel)
        #expect(progress.pictures == .needsModel)
        #expect(progress.speech == .needsModel)

        // The pane in Settings that shows them, as it reads them itself.
        guard PreviewImage.directory != nil else { return }
        let pane = SearchSettingsViewController(services: services, title: "Search", symbolName: "magnifyingglass")
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        pane.viewWillAppear()
        try await Task.sleep(for: .milliseconds(300))
        window.setContentSize(pane.view.fittingSize)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(pane.view, appearance: appearance, name: "settings-search-\(name)")
        }
        pane.viewWillDisappear()
    }

    @Test func theRowsSayWhereEachIndexStands() throws {
        let view = IndexingStatusView()
        view.show(IndexingProgress(
            text: .init(done: 25_100, total: 26_576), speech: .counted(.init(done: 12, total: 14)), words: .init(done: 4_000, total: 9_812),
            meaning: .counted(.init(done: 9_812, total: 9_812)), pictures: .needsModel
        ))
        #expect(view.details == ["25,100 of 26,576 frames", "12 of 14 recordings", "4,000 of 9,812 passages", "9,812 of 9,812 passages", "Requires the picture model"])

        guard PreviewImage.directory != nil else { return }
        for (stateName, progress) in [
            ("working", IndexingProgress(
                text: .init(done: 25_100, total: 26_576), speech: .counted(.init(done: 12, total: 14)), words: .init(done: 4_000, total: 9_812),
                meaning: .checking, pictures: .needsModel
            )),
            ("done", IndexingProgress(
                text: .init(done: 26_576, total: 26_576), speech: .needsModel, words: .init(done: 9_812, total: 9_812),
                meaning: .counted(.init(done: 9_812, total: 9_812)), pictures: .counted(.init(done: 26_576, total: 26_576))
            )),
        ] {
            view.show(progress)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let holder = NSStackView(views: [view])
            holder.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
            window.contentView = holder
            window.setContentSize(holder.fittingSize)
            window.layoutIfNeeded()
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                try PreviewImage.write(holder, appearance: appearance, name: "indexing-\(stateName)-\(name)")
            }
        }
    }
}
