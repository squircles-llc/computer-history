import AppKit
import Testing
@testable import App

/// How far indexing has come: the counts read from a library, and what Settings says
/// about them. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder) struct SearchReadinessTests {
    @Test(.timeLimit(.minutes(1))) func theCountsComeFromTheLibrary() async throws {
        let directory = TemporaryFolder.current.appending(path: "SearchReadinessTests-\(UUID().uuidString)")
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
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "SearchReadinessTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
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

    @Test func theStatusSaysWhatTheUserCanSearch() throws {
        let working = IndexingProgress(
            text: .init(done: 25_100, total: 26_576), speech: .counted(.init(done: 12, total: 14)), words: .init(done: 9_812, total: 9_812),
            meaning: .counted(.init(done: 9_000, total: 9_812)), pictures: .needsModel
        )
        let readiness = SearchReadiness(working)
        #expect(readiness.headline == "Preparing recordings for search…")
        #expect(readiness.work == [
            "Reading the text in 1,476 pictures of the screen", "Transcribing 2 audio recordings",
            "Preparing 812 pieces of text so search can find similar wording",
        ])
        #expect(readiness.needsDownload == "Search doesn’t include what pictures show until its model is installed.")
        let done = IndexingProgress(
            text: .init(done: 26_576, total: 26_576), speech: .needsModel, words: .init(done: 9_812, total: 9_812),
            meaning: .needsModel, pictures: .needsModel
        )
        #expect(SearchReadiness(done).headline == "Everything recorded can be searched.")
        #expect(SearchReadiness(done).fraction == nil && SearchReadiness(done).work.isEmpty)
        #expect(SearchReadiness(done).needsDownload == "Search doesn’t include what was said, similar wording, or what pictures show until their models are installed.")

        // The time left comes from how fast the stages went, the slowest of them.
        var estimate = SearchReadinessEstimate()
        let start = Date(timeIntervalSinceReferenceDate: 0)
        #expect(estimate.update(working, at: start) == (nil, true) as (TimeInterval?, Bool))
        var later = working
        later.text = .init(done: 25_200, total: 26_576)
        later.speech = .counted(.init(done: 13, total: 14))
        later.meaning = .counted(.init(done: 9_400, total: 9_812))
        let (seconds, _) = estimate.update(later, at: start.addingTimeInterval(20))
        // Text: 100 in 20 s, 1,376 left: 275 s. Speech: 1 in 20 s, 1 left: 20 s. Meaning: 400 in 20 s, 412 left.
        #expect(seconds.map { abs($0 - 275.2) < 0.1 } == true)
        #expect(SearchReadiness.duration(275) == "About 5 minutes remaining")
        #expect(SearchReadiness.duration(20) == "Less than a minute remaining")
        // A stage that did not move cannot be told.
        var stalled = SearchReadinessEstimate()
        _ = stalled.update(working, at: start)
        #expect(stalled.update(working, at: start.addingTimeInterval(20)) == (nil, false) as (TimeInterval?, Bool))

        guard PreviewImage.directory != nil else { return }
        let view = SearchReadinessView(width: 380)
        for (stateName, readiness) in [
            ("working", SearchReadiness(working, secondsRemaining: 275)),
            ("estimating", SearchReadiness(working, isEstimating: true)),
            ("done", SearchReadiness(done)),
        ] {
            view.show(readiness)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let holder = NSStackView(views: [view])
            holder.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
            window.contentView = holder
            window.setContentSize(holder.fittingSize)
            window.layoutIfNeeded()
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                try PreviewImage.write(holder, appearance: appearance, name: "search-status-\(stateName)-\(name)")
            }
            holder.removeView(view)
        }
    }
}
