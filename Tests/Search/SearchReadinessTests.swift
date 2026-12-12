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

        // The pane in Settings shows them once it has read them itself: the whole, then each kind of work.
        let (pane, window) = settingsPane(.search, services: services)
        defer { window.close() }
        pane.viewWillAppear()
        let status = try #require(pane.rowView("search.status"))
        while status.valueText != "Preparing…" { await Task.yield() }
        let kinds = ["text", "speech", "words", "meaning", "pictures"].compactMap { pane.rowView("search.status.\($0)") }
        #expect(kinds.map(\.row.title) == ["Text on Screen", "Speech", "Search Index", "Similar Wording", "Picture Contents"])
        #expect(kinds.map(\.valueText) == ["1 picture left", "Model Not Downloaded", "Up to Date", "Model Not Downloaded", "Model Not Downloaded"])
        #expect(status.progress?.isHidden == false && status.progress?.style == .bar && status.progress?.doubleValue == 2.0 / 3)
        #expect(status.noteText == "Estimating time remaining…")
        // Search finds the status as one row.
        let entries = SettingsCatalog(services: services).entries
        #expect(entries.contains { $0.destination.row == "search.status" } && !entries.contains { $0.destination.row?.hasPrefix("search.status.") == true })
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(pane.view, appearance: appearance, name: "settings-search-\(name)")
        }
        pane.viewDidDisappear()
    }

    @Test func theStatusSaysWhatTheUserCanSearch() throws {
        let working = IndexingProgress(
            text: .init(done: 25_100, total: 26_576), speech: .counted(.init(done: 12, total: 14)), words: .init(done: 9_812, total: 9_812),
            meaning: .counted(.init(done: 9_000, total: 9_812)), pictures: .needsModel
        )
        let readiness = SearchReadiness(working)
        #expect(readiness.value == "Preparing…" && readiness.note == nil)
        #expect(SearchReadiness.Kind.allCases.map(readiness.value(of:)) == ["1,476 pictures left", "2 recordings left", "Up to Date", "812 passages left", "Model Not Downloaded"])
        #expect(SearchReadiness(working, secondsRemaining: 275).note == "About 5 minutes remaining")
        #expect(SearchReadiness(working, isEstimating: true).note == "Estimating time remaining…")
        let done = IndexingProgress(
            text: .init(done: 26_576, total: 26_576), speech: .counted(.init(done: 14, total: 14)), words: .init(done: 9_812, total: 9_812),
            meaning: .counted(.init(done: 9_812, total: 9_812)), pictures: .counted(.init(done: 26_576, total: 26_576))
        )
        #expect(SearchReadiness(done).value == "Up to Date" && SearchReadiness(done).note == "Everything recorded can be searched." && SearchReadiness(done).fraction == nil)
        #expect(SearchReadiness.Kind.allCases.map(SearchReadiness(done).value(of:)) == Array(repeating: "Up to Date", count: 5))
        // What waits for a model is said in its own row, and the whole does not claim that everything can be searched.
        var lacking = done
        lacking.pictures = .needsModel
        #expect(SearchReadiness(lacking).value == "Up to Date" && SearchReadiness(lacking).note == nil && SearchReadiness(lacking).value(of: .pictures) == "Model Not Downloaded")
        // The index of words being made again, and a kind not counted yet.
        var rebuilding = done
        rebuilding.words = .init(done: 4_906, total: 9_812)
        rebuilding.meaning = .checking
        #expect(SearchReadiness(rebuilding).value(of: .words) == "50%" && SearchReadiness(rebuilding).value(of: .meaning) == "Checking…" && SearchReadiness(rebuilding).fraction != nil)
        // Before the first reading nothing is counted.
        #expect(SearchReadiness.checking.value == "Checking…" && SearchReadiness.checking.note == nil && SearchReadiness.checking.value(of: .text) == "Checking…")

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

        // The reader says a change once, and keeps the estimate between readings.
        let reader = SearchReadinessReader(clock: ContinuousClock()) { nil }
        @MainActor final class Count { var value = 0 }
        let count = Count()
        let observer = NotificationCenter.default.addObserver(forName: .searchReadinessDidChange, object: reader, queue: nil) { _ in MainActor.assumeIsolated { count.value += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }
        reader.take(working, at: start)
        reader.take(working, at: start.addingTimeInterval(1))
        #expect(count.value == 1 && reader.readiness.note == "Estimating time remaining…")
        reader.take(later, at: start.addingTimeInterval(20))
        #expect(count.value == 2 && reader.readiness.note == "About 5 minutes remaining")
    }
}
